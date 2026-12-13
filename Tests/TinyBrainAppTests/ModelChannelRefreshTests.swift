import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class ModelChannelRefreshTests: XCTestCase {
    private enum ProbeFailure: Error { case syntheticFailure }

    private struct ProbeCall: Sendable {
        let id: Int
        let alias: String
    }

    private actor SuspendedClaudeProbes {
        private var continuations: [Int: CheckedContinuation<String?, Never>] = [:]
        private var calls: [ProbeCall] = []
        private var active = 0
        private var maximumActive = 0

        func probe(_ alias: String) async -> String? {
            let call = ProbeCall(id: calls.count + 1, alias: alias)
            calls.append(call)
            active += 1
            maximumActive = max(maximumActive, active)
            let result = await withCheckedContinuation { continuations[call.id] = $0 }
            active -= 1
            return result
        }

        func startedAliases() -> Set<String> { Set(calls.map(\.alias)) }
        func callSnapshot() -> [ProbeCall] { calls }
        func activeCount() -> Int { active }
        func maximumActiveCount() -> Int { maximumActive }

        func release(_ call: ProbeCall, effectiveModel: String?) {
            continuations.removeValue(forKey: call.id)?.resume(returning: effectiveModel)
        }

        func releaseCalls(after callID: Int, effectiveModels: [String: String]) {
            for call in calls where call.id > callID {
                continuations.removeValue(forKey: call.id)?.resume(returning: effectiveModels[call.alias])
            }
        }
    }

    private actor GenerationCalls {
        private(set) var count = 0
        func record() { count += 1 }
        func recordedCount() -> Int { count }
    }

    private actor SuspendedFinalCommit {
        private var continuation: CheckedContinuation<Void, Never>?
        private var didStart = false

        func pause() async {
            didStart = true
            await withCheckedContinuation { continuation = $0 }
        }

        func started() -> Bool { didStart }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private actor ChannelDiscoverySnapshots {
        private var modelLists: [[String]] = []

        func discover(_ models: [String]) -> ModelChannelInventory {
            modelLists.append(models)
            let local = models.map { ModelChoice(channel: .ollama, model: $0, title: $0) }
            let claude = ["sonnet", "opus", "haiku"].map {
                ModelChoice(channel: .claude, model: $0, title: "Claude \($0)")
            }
            let codex = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "Codex fast", effectiveModel: "gpt-6-luna")
            return ModelChannelInventory(
                choices: local + claude + [codex],
                claudeStatus: "synthetic Claude aliases",
                codexStatus: "synthetic Codex catalog"
            )
        }

        func snapshots() -> [[String]] { modelLists }
    }

    private struct Fixture {
        let model: BrainModel
        let preferences: UserDefaults
        let suite: String
        let root: URL
        let generationCalls: GenerationCalls

        func cleanup() {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private actor SuspendedStamp {
        private var continuation: CheckedContinuation<String?, Never>?
        private var firstReadStarted = false
        private var didReleaseFirstRead = false
        private var readCount = 0
        private let values: [String?]
        private let suspendFirstRead: Bool

        init(values: [String?] = ["source-stamp-1", "source-stamp-1"], suspendFirstRead: Bool = false) {
            self.values = values
            self.suspendFirstRead = suspendFirstRead
        }

        func current() async -> String? {
            let index = readCount
            readCount += 1
            if suspendFirstRead && !didReleaseFirstRead {
                firstReadStarted = true
                return await withCheckedContinuation { continuation = $0 }
            }
            return values[min(index, values.count - 1)]
        }

        func started() -> Bool { firstReadStarted }
        func reads() -> Int { readCount }

        func releaseFirstRead(with value: String? = "source-stamp-1") {
            didReleaseFirstRead = true
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    func testSavedCodexIsUsableWhileUnverifiedClaudeProbesArePending() async throws {
        let suite = "tinybrain-channel-refresh-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-channel-refresh-" + UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let savedFast = "codex:gpt-6-luna"
        let savedSmart = "claude:sonnet"
        preferences.set(savedFast, forKey: "assistant.shortRoute")
        preferences.set(savedSmart, forKey: "assistant.replyRoute")
        preferences.set("legacy-local-fast", forKey: "localModel")
        preferences.set("legacy-local-analysis", forKey: "analysisModel")
        preferences.set("old-source-stamp", forKey: "claude.cliStamp")
        preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
        preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")

        let local = ModelChoice(channel: .ollama, model: "local-fast", title: "Local fast")
        let codex = ModelChoice(
            channel: .codex, model: "gpt-6-luna", title: "Codex fast", effectiveModel: "gpt-6-luna"
        )
        let claudeAliases = ["sonnet", "opus", "haiku"].map {
            ModelChoice(channel: .claude, model: $0, title: "Claude \($0)")
        }
        let inventory = ModelChannelInventory(
            choices: [local] + claudeAliases + [codex],
            claudeStatus: "synthetic aliases discovered",
            codexStatus: "synthetic Codex catalog"
        )
        let probes = SuspendedClaudeProbes()
        let stamp = SuspendedStamp(suspendFirstRead: true)
        let generationCalls = GenerationCalls()
        let model = BrainModel(
            dataRoot: root,
            preferences: preferences,
            startsServices: false,
            loadModels: { ["local-fast"] },
            memoryInference: { _, _, _, _ in
                await generationCalls.record()
                return "synthetic output"
            },
            channelDiscovery: { _ in inventory },
            claudeModelProbe: { alias in
                guard let effective = await probes.probe(alias) else { throw ProbeFailure.syntheticFailure }
                return effective
            },
            claudeCLIStamp: { await stamp.current() }
        )
        model.models = ["local-fast"]
        _ = try model.store?.createNote(title: "Synthetic lookup", body: "synthetic lookup words")
        model.selectedSection = BrainSection.library
        model.query = "synthetic lookup"

        let refresh = Task { await model.refreshModelChannels() }
        let stampStarted = await waitUntil { await stamp.started() }
        XCTAssertTrue(stampStarted, "The initial CLI stamp should suspend through the injected provider")

        XCTAssertEqual(model.fastChoice?.id, savedFast, "Codex/local choices should publish before awaiting the CLI stamp")
        XCTAssertNil(model.smartChoice, "A discovered but unverified Claude alias must stay unavailable")
        XCTAssertEqual(preferences.string(forKey: "assistant.shortRoute"), savedFast)
        XCTAssertEqual(preferences.string(forKey: "assistant.replyRoute"), savedSmart)
        XCTAssertEqual(preferences.string(forKey: "localModel"), "legacy-local-fast")
        XCTAssertEqual(preferences.string(forKey: "analysisModel"), "legacy-local-analysis")
        XCTAssertEqual(preferences.string(forKey: "claude.cliStamp"), "old-source-stamp")

        await stamp.releaseFirstRead(with: "source-stamp-1")
        let probesSuspended = await waitUntil { await probes.startedAliases().count == 3 }
        XCTAssertTrue(probesSuspended, "Synthetic Claude checks should be suspended without invoking real CLI paths")

        XCTAssertEqual(model.fastChoice?.id, savedFast)
        XCTAssertNil(model.smartChoice, "A discovered but unverified Claude alias must stay unavailable")
        XCTAssertEqual(preferences.string(forKey: "assistant.shortRoute"), savedFast)
        XCTAssertEqual(preferences.string(forKey: "assistant.replyRoute"), savedSmart)
        XCTAssertEqual(preferences.string(forKey: "localModel"), "legacy-local-fast")
        XCTAssertEqual(preferences.string(forKey: "analysisModel"), "legacy-local-analysis")
        XCTAssertEqual(preferences.string(forKey: "claude.cliStamp"), "old-source-stamp")

        model.ask()
        XCTAssertTrue(model.answer.contains("недоступна"))
        let generationCount = await generationCalls.recordedCount()
        XCTAssertEqual(generationCount, 0, "No model-generation callback may run for an unresolved saved route")

        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value
    }

    func testCurrentStampCachePublishesBeforeMissingFamilyProbesFinish() async {
        let stamp = SuspendedStamp(suspendFirstRead: true)
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels() }
        let stampStarted = await waitUntil { await stamp.started() }
        XCTAssertTrue(stampStarted)
        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertNil(fixture.model.smartChoice, "The cached Claude choice waits for source identity validation")

        await stamp.releaseFirstRead()
        let missingProbesStarted = await waitUntil { await probes.callSnapshot().count == 2 }
        XCTAssertTrue(missingProbesStarted)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
        let startedCalls = await probes.callSnapshot()
        XCTAssertFalse(startedCalls.contains { $0.alias == "sonnet" })

        let calls = await probes.callSnapshot()
        for call in calls {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
    }

    func testNilStampWithholdsClaudeAndClearsObsoleteConfirmationWithoutProbing() async {
        let stamp = SuspendedStamp(values: [nil])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("old-source-stamp", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }

        await fixture.model.refreshModelChannels()

        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.cliStamp"))
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        let probeCalls = await probes.callSnapshot()
        XCTAssertTrue(probeCalls.isEmpty, "An unknown CLI identity must prevent all alias probes")
    }

    func testNilInitialStampAppliesDefaultsOnlyToEmptyRoles() async {
        let stamp = SuspendedStamp(values: [nil])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], savedFast: "", savedSmart: "",
            probes: probes, stamp: stamp
        )
        defer { fixture.cleanup() }

        await fixture.model.refreshModelChannels()

        XCTAssertEqual(fixture.model.assistant.shortRoute, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.model.assistant.replyRoute, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.model.smartChoice?.id, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.model.selectedMemoryRoute, fixture.model.assistant.replyRoute)
    }

    func testNilInitialStampDoesNotReplaceSavedMissingOnlineRoutes() async {
        let stamp = SuspendedStamp(values: [nil])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"],
            savedFast: "codex:missing-fast",
            savedSmart: "claude:missing-smart",
            probes: probes, stamp: stamp
        )
        defer { fixture.cleanup() }

        await fixture.model.refreshModelChannels()

        XCTAssertNil(fixture.model.fastChoice)
        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.shortRoute, "codex:missing-fast")
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:missing-smart")
        XCTAssertTrue(fixture.model.channelInventory.choices.contains { $0.id == "ollama:local-fast" })
    }

    func testNilStampWithdrawsPreviouslyConfirmedInMemoryClaudeCache() async {
        let stamp = SuspendedStamp(values: ["source-stamp-1", "source-stamp-1", nil])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(localModels: ["local-fast"], probes: probes, stamp: stamp)
        defer { fixture.cleanup() }

        let firstRefresh = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await firstRefresh.value
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.verified.sonnet"), "claude-sonnet-4-5")

        await fixture.model.refreshModelChannels()

        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertNil(fixture.preferences.string(forKey: "claude.cliStamp"))
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        let callsAfterNilStamp = await probes.callSnapshot()
        XCTAssertEqual(callsAfterNilStamp.count, 3, "A nil current stamp must not start another family probe")
    }

    func testChangedFinalStampWithdrawsEarlyCachedClaudeWithoutRewritingRoutes() async {
        let stamp = SuspendedStamp(values: ["source-stamp-1", "source-stamp-2"])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 2 }
        XCTAssertTrue(probesStarted)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-1")

        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value

        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet", "A rejected source snapshot must not rewrite the saved route")
        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-2")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
    }

    func testModelListChangingAwayAndBackInvalidatesTheOldReceipt() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let oldCheck = Date().addingTimeInterval(-60)
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                for alias in ["sonnet", "opus", "haiku"] {
                    preferences.set(Self.effectiveModel(for: alias), forKey: "claude.verified.\(alias)")
                    preferences.set(oldCheck, forKey: "claude.verifiedAt.\(alias)")
                }
            }
        )
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels(forceClaudeProbe: true) }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        fixture.model.models = ["temporary-local"]
        fixture.model.models = ["local-fast"]

        await probes.releaseCalls(after: 0, effectiveModels: [
            "opus": "claude-opus-5-5", "haiku": "claude-haiku-4-5"
        ])
        await refresh.value

        XCTAssertEqual(fixture.preferences.string(forKey: "claude.verified.sonnet"), "claude-sonnet-4-5")
        XCTAssertEqual(fixture.preferences.object(forKey: "claude.verifiedAt.sonnet") as? Date, oldCheck)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
    }

    func testRouteSelectionDuringRefreshIsPerRoleAndPreservesExplicitLocalFastChoice() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], savedFast: "codex:gpt-6-luna", savedSmart: "",
            probes: probes, stamp: stamp
        )
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)

        fixture.model.selectFastRoute("ollama:local-fast")
        fixture.model.selectFastRoute("ollama:local-fast") // explicit repeat still advances this role's selection revision
        XCTAssertEqual(fixture.model.assistant.shortRoute, "ollama:local-fast")
        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value

        XCTAssertEqual(fixture.model.assistant.shortRoute, "ollama:local-fast")
        XCTAssertEqual(fixture.model.smartChoice?.channel, .claude, "The untouched smart role still receives final route policy")
        XCTAssertEqual(fixture.model.selectedMemoryRoute, fixture.model.assistant.replyRoute)
    }

    func testLocalOnlyPartialKeepsBothChosenRoutesWhenOnlineChoicesMerge() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let localInventory = ModelChannelInventory(
            choices: [
                ModelChoice(channel: .ollama, model: "local-fast", title: "Local fast"),
                ModelChoice(channel: .ollama, model: "local-smart", title: "Local smart")
            ] + ["sonnet", "opus", "haiku"].map {
                ModelChoice(channel: .claude, model: $0, title: "Claude \($0)")
            },
            claudeStatus: "synthetic Claude aliases",
            codexStatus: "synthetic Codex offline"
        )
        let fixture = makeFixture(
            localModels: ["local-fast", "local-smart"], savedFast: "", savedSmart: "",
            probes: probes, stamp: stamp,
            channelDiscovery: { _ in localInventory }
        )
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        XCTAssertEqual(
            ModelRoutePolicy.visibleChoices(fixture.model.channelInventory.choices).map(\.id),
            ["ollama:local-fast", "ollama:local-smart"],
            "Local choices remain selectable while unverified Claude aliases are hidden"
        )

        fixture.model.selectFastRoute("ollama:local-fast")
        fixture.model.selectSmartRoute("ollama:local-smart")
        fixture.model.selectSmartRoute("ollama:local-smart")
        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value

        XCTAssertEqual(fixture.model.fastChoice?.id, "ollama:local-fast")
        XCTAssertEqual(fixture.model.smartChoice?.id, "ollama:local-smart")
        XCTAssertEqual(fixture.model.assistant.shortRoute, "ollama:local-fast")
        XCTAssertEqual(fixture.model.assistant.replyRoute, "ollama:local-smart")
        XCTAssertEqual(fixture.model.selectedMemoryRoute, fixture.model.assistant.replyRoute)
    }

    func testForcedProbeFailureEvictsCachedAliasFromInventoryAndPersistentCache() async {
        let stamp = SuspendedStamp(values: ["source-stamp-1", "source-stamp-1", "source-stamp-1", "source-stamp-1"])
        let probes = SuspendedClaudeProbes()
        let oldCheck = Date().addingTimeInterval(-60)
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                for alias in ["sonnet", "opus", "haiku"] {
                    preferences.set(Self.effectiveModel(for: alias), forKey: "claude.verified.\(alias)")
                    preferences.set(oldCheck, forKey: "claude.verifiedAt.\(alias)")
                }
            }
        )
        defer { fixture.cleanup() }

        let forced = Task { await fixture.model.refreshModelChannels(forceClaudeProbe: true) }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet", "Current-stamp cache may remain visible during forced recheck")

        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: call.alias == "sonnet" ? nil : Self.effectiveModel(for: call.alias))
        }
        await forced.value
        XCTAssertNil(fixture.model.smartChoice, "A forced failure must remove the cached choice")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        XCTAssertNil(fixture.preferences.object(forKey: "claude.verifiedAt.sonnet"))

        let nextRefresh = Task { await fixture.model.refreshModelChannels() }
        let sonnetRechecked = await waitUntil {
            let calls = await probes.callSnapshot()
            return calls.count == 4 && calls.last?.alias == "sonnet"
        }
        XCTAssertTrue(sonnetRechecked, "The in-memory cache must not resurrect the failed alias")
        let retry = await probes.callSnapshot().last
        if let retry { await probes.release(retry, effectiveModel: "claude-sonnet-4-5") }
        for call in await probes.callSnapshot() where call.id > 4 {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await nextRefresh.value
    }

    func testRefreshCallerCancellationCannotCancelCoalescedLatestOwnerOrOverlapProbeGroups() async {
        let stamp = SuspendedStamp(values: Array(repeating: "source-stamp-1", count: 6))
        let probes = SuspendedClaudeProbes()
        let discoveries = ChannelDiscoverySnapshots()
        let oldCheck = Date().addingTimeInterval(-60)
        let fixture = makeFixture(
            localModels: ["old-local"], probes: probes, stamp: stamp,
            channelDiscovery: { models in await discoveries.discover(models) },
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                for alias in ["sonnet", "opus", "haiku"] {
                    preferences.set(Self.effectiveModel(for: alias), forKey: "claude.verified.\(alias)")
                    preferences.set(oldCheck, forKey: "claude.verifiedAt.\(alias)")
                }
            }
        )
        defer { fixture.cleanup() }

        let originalCaller = Task { await fixture.model.refreshModelChannels(forceClaudeProbe: true) }
        let oldGroupStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(oldGroupStarted)
        originalCaller.cancel()

        fixture.model.models = ["middle-local"]
        await fixture.model.refreshModelChannels(forceClaudeProbe: false)
        fixture.model.models = ["latest-local"]
        await fixture.model.refreshModelChannels(forceClaudeProbe: false)
        let discoveredBeforeDrain = await discoveries.snapshots()
        XCTAssertEqual(discoveredBeforeDrain, [["old-local"]])

        await probes.releaseCalls(after: 0, effectiveModels: [
            "opus": "claude-opus-5-5", "haiku": "claude-haiku-4-5"
        ])
        let latestGroupStarted = await waitUntil {
            let calls = await probes.callSnapshot()
            let snapshots = await discoveries.snapshots()
            return calls.count == 6 && snapshots == [["old-local"], ["latest-local"]]
        }
        XCTAssertTrue(latestGroupStarted, "Coalescing should retain only the newest model snapshot")
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet", "Stale forced failure must not evict the still-current cached alias")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.verified.sonnet"), "claude-sonnet-4-5")
        let firstMaximumActive = await probes.maximumActiveCount()
        XCTAssertLessThanOrEqual(firstMaximumActive, 3, "The latest group must wait until every old callback drains")

        await probes.releaseCalls(after: 3, effectiveModels: [
            "sonnet": "claude-sonnet-4-5", "opus": "claude-opus-5-5", "haiku": "claude-haiku-4-5"
        ])
        await originalCaller.value
        XCTAssertFalse(fixture.model.isRefreshingChannels)
        XCTAssertTrue(fixture.model.channelInventory.choices.contains { $0.id == "ollama:latest-local" })
        XCTAssertGreaterThan(
            fixture.preferences.object(forKey: "claude.verifiedAt.sonnet") as? Date ?? .distantPast,
            oldCheck,
            "A new owner must commit even after the original caller was canceled"
        )
        let finalMaximumActive = await probes.maximumActiveCount()
        XCTAssertLessThanOrEqual(finalMaximumActive, 3)
    }

    func testCoalescedRefreshRetainsForceRequestedByAnEarlierPendingRefresh() async {
        let stamp = SuspendedStamp(values: Array(repeating: "source-stamp-1", count: 5))
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["old-local"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date().addingTimeInterval(-60), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }

        let first = Task { await fixture.model.refreshModelChannels(forceClaudeProbe: false) }
        let firstGroupStarted = await waitUntil { await probes.callSnapshot().count == 2 }
        XCTAssertTrue(firstGroupStarted)

        fixture.model.models = ["intermediate-local"]
        await fixture.model.refreshModelChannels(forceClaudeProbe: true)
        fixture.model.models = ["latest-local"]
        await fixture.model.refreshModelChannels(forceClaudeProbe: false)
        await probes.releaseCalls(after: 0, effectiveModels: [
            "opus": "claude-opus-5-5", "haiku": "claude-haiku-4-5"
        ])

        let forcedLatestGroupStarted = await waitUntil { await probes.callSnapshot().count == 5 }
        XCTAssertTrue(forcedLatestGroupStarted, "The merged pending refresh should retain the earlier force request")
        let calls = await probes.callSnapshot()
        XCTAssertTrue(calls.contains { $0.id > 2 && $0.alias == "sonnet" })
        for call in calls where call.id > 2 {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await first.value
        XCTAssertTrue(fixture.model.channelInventory.choices.contains { $0.id == "ollama:latest-local" })
    }

    func testManualProbeIsRejectedWhileRefreshOwnsChannels() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(localModels: ["local-fast"], probes: probes, stamp: stamp)
        defer { fixture.cleanup() }

        let refresh = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        await fixture.model.probeClaude(alias: "sonnet")
        XCTAssertTrue(fixture.model.claudeProbeStatus?.contains("не запущено") == true)
        let callsDuringRefresh = await probes.callSnapshot()
        XCTAssertEqual(callsDuringRefresh.count, 3, "The manual probe must not dispatch during a refresh")

        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await refresh.value
    }

    func testRefreshRequestedDuringManualProbeRunsOnlyAfterManualCallbackDrains() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(localModels: ["local-fast"], probes: probes, stamp: stamp)
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        let manual = Task { await fixture.model.probeClaude(alias: "sonnet") }
        let manualStarted = await waitUntil { await probes.callSnapshot().count == 1 }
        XCTAssertTrue(manualStarted)
        await fixture.model.refreshModelChannels()
        XCTAssertTrue(fixture.model.isRefreshingChannels)

        let first = await probes.callSnapshot()[0]
        await probes.release(first, effectiveModel: "claude-sonnet-4-5")
        let refreshStarted = await waitUntil { await probes.callSnapshot().count == 4 }
        XCTAssertTrue(refreshStarted, "The queued refresh begins after the single manual probe has returned")
        let maximumActive = await probes.maximumActiveCount()
        XCTAssertLessThanOrEqual(maximumActive, 3, "The old manual callback must be drained before the family group starts")

        for call in await probes.callSnapshot() where call.id > 1 {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        await manual.value
        let refreshFinished = await waitUntil { !fixture.model.isRefreshingChannels }
        XCTAssertTrue(refreshFinished)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
    }

    func testManualProbeWithdrawsOldStampCacheBeforeNewSourceFailure() async {
        let stamp = SuspendedStamp(values: ["source-stamp-2", "source-stamp-2"])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        let manual = Task { await fixture.model.probeClaude(alias: "sonnet") }
        let probeStarted = await waitUntil { await probes.callSnapshot().count == 1 }
        XCTAssertTrue(probeStarted)
        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertNil(fixture.model.smartChoice, "Old-source Claude cache must be withdrawn before probing the new source")
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-2")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))

        let probe = await probes.callSnapshot()[0]
        await probes.release(probe, effectiveModel: nil)
        await manual.value
        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet")
        XCTAssertTrue(fixture.model.claudeProbeStatus?.contains("не підтверджено") == true)
    }

    func testManualNilInitialStampWithdrawsCachedClaudeWithoutProbing() async {
        let stamp = SuspendedStamp(values: [nil])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        await fixture.model.probeClaude(alias: "sonnet")

        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.cliStamp"))
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        let probeCalls = await probes.callSnapshot()
        XCTAssertTrue(probeCalls.isEmpty)
    }

    func testManualProbeWithdrawsS1CacheWhenStampChangesToS2DuringProbe() async {
        let stamp = SuspendedStamp(values: ["source-stamp-1", "source-stamp-2"])
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                preferences.set("claude-sonnet-4-5", forKey: "claude.verified.sonnet")
                preferences.set(Date(), forKey: "claude.verifiedAt.sonnet")
            }
        )
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        let manual = Task { await fixture.model.probeClaude(alias: "sonnet") }
        let probeStarted = await waitUntil { await probes.callSnapshot().count == 1 }
        XCTAssertTrue(probeStarted)
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet", "S1 remains valid until the final stamp comparison")
        let probe = await probes.callSnapshot()[0]
        await probes.release(probe, effectiveModel: "claude-sonnet-4-5")
        await manual.value

        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.replyRoute, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-2")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
    }

    func testManualProbePublishesAndPersistsOnlyAfterCurrentStampRecheck() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let fixture = makeFixture(localModels: ["local-fast"], probes: probes, stamp: stamp)
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        let manual = Task { await fixture.model.probeClaude(alias: "sonnet") }
        let probeStarted = await waitUntil { await probes.callSnapshot().count == 1 }
        XCTAssertTrue(probeStarted)
        XCTAssertNil(fixture.model.smartChoice, "A new family result remains private while the probe is suspended")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))

        let probe = await probes.callSnapshot()[0]
        await probes.release(probe, effectiveModel: "claude-sonnet-4-5")
        await manual.value

        XCTAssertEqual(fixture.model.fastChoice?.id, "codex:gpt-6-luna")
        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-1")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.verified.sonnet"), "claude-sonnet-4-5")
        XCTAssertFalse(fixture.model.isProbingClaude)
    }

    func testCancelledCallerCannotCommitProbeResultsWhenReleasedImmediately() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let oldCheck = Date().addingTimeInterval(-60)
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            seed: { preferences in
                preferences.set("source-stamp-1", forKey: "claude.cliStamp")
                for alias in ["sonnet", "opus", "haiku"] {
                    preferences.set(Self.effectiveModel(for: alias), forKey: "claude.verified.\(alias)")
                    preferences.set(oldCheck, forKey: "claude.verifiedAt.\(alias)")
                }
            }
        )
        defer { fixture.cleanup() }

        let caller = Task { await fixture.model.refreshModelChannels(forceClaudeProbe: true) }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        caller.cancel()
        await probes.releaseCalls(after: 0, effectiveModels: [
            "opus": "claude-opus-5-5", "haiku": "claude-haiku-4-5"
        ])
        await caller.value

        XCTAssertEqual(fixture.model.smartChoice?.id, "claude:sonnet")
        XCTAssertEqual(fixture.preferences.string(forKey: "claude.verified.sonnet"), "claude-sonnet-4-5")
        XCTAssertEqual(fixture.preferences.object(forKey: "claude.verifiedAt.sonnet") as? Date, oldCheck)
        XCTAssertFalse(fixture.model.isRefreshingChannels)
    }

    func testRefreshCancellationBeforeFinalCommitCannotPublishOrPersist() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let commit = SuspendedFinalCommit()
        let fixture = makeFixture(
            localModels: ["local-fast"], savedFast: "", savedSmart: "",
            probes: probes, stamp: stamp,
            channelBeforeFinalCommit: { await commit.pause() }
        )
        defer { fixture.cleanup() }

        let caller = Task { await fixture.model.refreshModelChannels() }
        let probesStarted = await waitUntil { await probes.callSnapshot().count == 3 }
        XCTAssertTrue(probesStarted)
        for call in await probes.callSnapshot() {
            await probes.release(call, effectiveModel: Self.effectiveModel(for: call.alias))
        }
        let finalCommitReached = await waitUntil { await commit.started() }
        XCTAssertTrue(finalCommitReached)
        caller.cancel()
        await commit.release()
        await caller.value

        XCTAssertNil(fixture.preferences.string(forKey: "claude.cliStamp"))
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        XCTAssertNil(fixture.model.smartChoice)
        XCTAssertEqual(fixture.model.assistant.shortRoute, "")
        XCTAssertEqual(fixture.model.assistant.replyRoute, "")
    }

    func testManualProbeCancellationBeforeFinalCommitCannotPublishOrPersist() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let commit = SuspendedFinalCommit()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            channelBeforeFinalCommit: { await commit.pause() },
            seed: { $0.set("source-stamp-1", forKey: "claude.cliStamp") }
        )
        defer { fixture.cleanup() }
        fixture.model.channelInventory = Self.syntheticInventory(localModels: ["local-fast"])

        let caller = Task { await fixture.model.probeClaude(alias: "sonnet") }
        let probeStarted = await waitUntil { await probes.callSnapshot().count == 1 }
        XCTAssertTrue(probeStarted)
        let probe = await probes.callSnapshot()[0]
        await probes.release(probe, effectiveModel: "claude-sonnet-4-5")
        let finalCommitReached = await waitUntil { await commit.started() }
        XCTAssertTrue(finalCommitReached)
        caller.cancel()
        await commit.release()
        await caller.value

        XCTAssertEqual(fixture.preferences.string(forKey: "claude.cliStamp"), "source-stamp-1")
        XCTAssertNil(fixture.preferences.string(forKey: "claude.verified.sonnet"))
        XCTAssertNil(fixture.model.smartChoice)
    }

    func testAlreadyCancelledCallerDoesNotStartChannelDiscoveryOrProbe() async {
        let stamp = SuspendedStamp()
        let probes = SuspendedClaudeProbes()
        let discoveries = ChannelDiscoverySnapshots()
        let fixture = makeFixture(
            localModels: ["local-fast"], probes: probes, stamp: stamp,
            channelDiscovery: { models in await discoveries.discover(models) }
        )
        defer { fixture.cleanup() }

        let cancelledCaller = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await fixture.model.refreshModelChannels()
        }
        await cancelledCaller.value

        let discoveryCalls = await discoveries.snapshots()
        let probeCalls = await probes.callSnapshot()
        XCTAssertTrue(discoveryCalls.isEmpty)
        XCTAssertTrue(probeCalls.isEmpty)
        XCTAssertFalse(fixture.model.isRefreshingChannels)
    }

    func testLocalOnlyRefreshPreservesBothExplicitLocalRoutes() async {
        let suite = "tinybrain-local-channel-refresh-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-local-channel-refresh-" + UUID().uuidString)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        preferences.set("ollama:local-fast", forKey: "assistant.shortRoute")
        preferences.set("ollama:local-smart", forKey: "assistant.replyRoute")
        let probes = SuspendedClaudeProbes()
        let stamps = SuspendedStamp()
        let model = BrainModel(
            dataRoot: root,
            preferences: preferences,
            startsServices: false,
            loadModels: { ["local-fast", "local-smart"] },
            channelDiscovery: { _ in
                ModelChannelInventory(
                    choices: [
                        ModelChoice(channel: .ollama, model: "local-fast", title: "Local fast"),
                        ModelChoice(channel: .ollama, model: "local-smart", title: "Local smart")
                    ],
                    claudeStatus: "synthetic local-only inventory",
                    codexStatus: "synthetic offline"
                )
            },
            claudeModelProbe: { alias in
                guard let effective = await probes.probe(alias) else { throw ProbeFailure.syntheticFailure }
                return effective
            },
            claudeCLIStamp: { await stamps.current() }
        )
        model.models = ["local-fast", "local-smart"]

        await model.refreshModelChannels()

        XCTAssertEqual(model.fastChoice?.id, "ollama:local-fast")
        XCTAssertEqual(model.smartChoice?.id, "ollama:local-smart")
        XCTAssertEqual(model.assistant.shortRoute, "ollama:local-fast")
        XCTAssertEqual(model.assistant.replyRoute, "ollama:local-smart")
        let probeCalls = await probes.callSnapshot()
        XCTAssertTrue(probeCalls.isEmpty)
        let stampReads = await stamps.reads()
        XCTAssertEqual(stampReads, 0)
    }

    private func makeFixture(
        localModels: [String],
        savedFast: String? = "codex:gpt-6-luna",
        savedSmart: String? = "claude:sonnet",
        probes: SuspendedClaudeProbes,
        stamp: SuspendedStamp,
        channelDiscovery: BrainModel.LocalModelChannelDiscovery? = nil,
        channelBeforeFinalCommit: (@Sendable () async -> Void)? = nil,
        seed: @MainActor (UserDefaults) -> Void = { _ in }
    ) -> Fixture {
        let suite = "tinybrain-channel-refresh-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        if let savedFast { preferences.set(savedFast, forKey: "assistant.shortRoute") }
        if let savedSmart { preferences.set(savedSmart, forKey: "assistant.replyRoute") }
        preferences.set(localModels.first ?? "legacy-local-fast", forKey: "localModel")
        preferences.set("legacy-local-analysis", forKey: "analysisModel")
        seed(preferences)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-channel-refresh-" + UUID().uuidString)
        let generationCalls = GenerationCalls()
        let discovery = channelDiscovery ?? { Self.syntheticInventory(localModels: $0) }
        let model = BrainModel(
            dataRoot: root,
            preferences: preferences,
            startsServices: false,
            loadModels: { localModels },
            memoryInference: { _, _, _, _ in
                await generationCalls.record()
                return "synthetic output"
            },
            channelDiscovery: discovery,
            claudeModelProbe: { alias in
                guard let effective = await probes.probe(alias) else { throw ProbeFailure.syntheticFailure }
                return effective
            },
            claudeCLIStamp: { await stamp.current() },
            channelBeforeFinalCommit: channelBeforeFinalCommit
        )
        model.models = localModels
        return Fixture(
            model: model, preferences: preferences, suite: suite,
            root: root, generationCalls: generationCalls
        )
    }

    private static func syntheticInventory(localModels: [String]) -> ModelChannelInventory {
        let local = localModels.map { ModelChoice(channel: .ollama, model: $0, title: $0) }
        let claude = ["sonnet", "opus", "haiku"].map {
            ModelChoice(channel: .claude, model: $0, title: "Claude \($0)")
        }
        let codex = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "Codex fast", effectiveModel: "gpt-6-luna")
        return ModelChannelInventory(
            choices: local + claude + [codex],
            claudeStatus: "synthetic Claude aliases",
            codexStatus: "synthetic Codex catalog"
        )
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    private static func effectiveModel(for alias: String) -> String? {
        switch alias {
        case "sonnet": return "claude-sonnet-4-5"
        case "opus": return "claude-opus-5-5"
        case "haiku": return "claude-haiku-4-5"
        default: return nil
        }
    }
}
