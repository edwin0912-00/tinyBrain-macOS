import XCTest
import TinyBrainCore
@testable import TinyBrain

@MainActor
final class LocalPreviewWarmupTests: XCTestCase {
    private struct Fixture {
        let model: BrainModel
        let preferences: UserDefaults
        let suite: String
        let root: URL

        func cleanup() {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private struct WarmupCall: Equatable {
        let model: String
        let keepAliveMinutes: Int
    }

    @MainActor
    private final class WarmupClock {
        private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)

        func advance(by interval: TimeInterval) {
            now.addTimeInterval(interval)
        }
    }

    @MainActor
    private final class WarmupProbe {
        private(set) var calls: [WarmupCall] = []
        private(set) var activeCalls = 0
        private(set) var maximumConcurrentCalls = 0
        private var blockedCallNumbers: Set<Int>
        private var continuations: [Int: CheckedContinuation<LocalPreviewWarmupResult, Never>] = [:]
        private var queuedResults: [String: [LocalPreviewWarmupResult]] = [:]

        init(blockedCallNumbers: Set<Int> = []) {
            self.blockedCallNumbers = blockedCallNumbers
        }

        func enqueue(_ result: LocalPreviewWarmupResult, for model: String) {
            queuedResults[model, default: []].append(result)
        }

        func preload(model: String, keepAliveMinutes: Int) async throws -> LocalPreviewWarmupResult {
            calls.append(WarmupCall(model: model, keepAliveMinutes: keepAliveMinutes))
            activeCalls += 1
            maximumConcurrentCalls = max(maximumConcurrentCalls, activeCalls)
            defer { activeCalls -= 1 }
            let callNumber = calls.count
            if blockedCallNumbers.remove(callNumber) != nil {
                return await withCheckedContinuation { continuations[callNumber] = $0 }
            }
            if var results = queuedResults[model], !results.isEmpty {
                let result = results.removeFirst()
                queuedResults[model] = results
                return result
            }
            return .ready(model: model, expiresAt: Date().addingTimeInterval(600))
        }

        func release(_ callNumber: Int, with result: LocalPreviewWarmupResult) {
            continuations.removeValue(forKey: callNumber)?.resume(returning: result)
        }
    }

    @MainActor
    private final class ChannelDiscoveryProbe {
        private(set) var started = false
        private(set) var released = false
        private(set) var requestedModels: [String] = []
        private var continuation: CheckedContinuation<ModelChannelInventory, Never>?

        func discover(_ models: [String]) async -> ModelChannelInventory {
            started = true
            requestedModels = models
            return await withCheckedContinuation { continuation = $0 }
        }

        func release(with inventory: ModelChannelInventory) {
            released = true
            continuation?.resume(returning: inventory)
            continuation = nil
        }
    }

    func testRefreshSchedulesOneMockWarmupWhileChannelDiscoveryIsBlockedAndDictionaryReturns() async throws {
        let modelName = "synthetic-preview"
        let warmup = WarmupProbe(blockedCallNumbers: [1])
        let discovery = ChannelDiscoveryProbe()
        let choice = ModelChoice(channel: .ollama, model: modelName, title: modelName)
        let inventory = ModelChannelInventory(
            choices: [choice], claudeStatus: "synthetic", codexStatus: "synthetic"
        )
        let fixture = makeFixture(
            selectedModel: modelName,
            autoLocal: true,
            installedModels: [modelName],
            warmup: { model, keepAlive in try await warmup.preload(model: model, keepAliveMinutes: keepAlive) },
            channelDiscovery: { await discovery.discover($0) }
        )
        defer { fixture.cleanup() }
        let routeBefore = fixture.model.assistant.shortRoute
        let refresh = Task { await fixture.model.refreshModels() }

        let discoveryStarted = await waitUntil { discovery.started }
        XCTAssertTrue(discoveryStarted, "The injected channel discovery should be suspended without calling real CLI/auth paths")
        let warmupStarted = await waitUntil { warmup.calls.count == 1 }
        XCTAssertTrue(warmupStarted, "Installed local names must schedule a warmup while channel discovery remains suspended")
        XCTAssertFalse(discovery.released)
        XCTAssertEqual(discovery.requestedModels, [modelName])
        XCTAssertEqual(warmup.calls, [WarmupCall(model: modelName, keepAliveMinutes: 10)])

        fixture.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        let dictionaryPreview = await fixture.model.completion(prefix: "Write tiny voice", after: "")
        XCTAssertEqual(dictionaryPreview?.text, "tinyVoice")
        XCTAssertEqual(warmup.calls.count, 1, "Repeated idle activity must join the one in-flight job")
        XCTAssertEqual(fixture.model.selectedModel, modelName)
        XCTAssertEqual(fixture.model.assistant.shortRoute, routeBefore, "Warmup must not change either user-selected route")

        warmup.release(1, with: .ready(model: modelName, expiresAt: Date().addingTimeInterval(600)))
        discovery.release(with: inventory)
        await refresh.value
        XCTAssertTrue(fixture.model.localPreviewWarmupStatus.contains("Останній результат прогріву"))
        XCTAssertTrue(fixture.model.localPreviewWarmupStatus.contains("можуть змінити резидентність"))
    }

    func testDefaultServiceModeBusyMemoryPressureAndAutoOffSuppressWarmup() async {
        let noRuntime = makeFixture(
            selectedModel: "synthetic-preview", autoLocal: true,
            installedModels: ["synthetic-preview"], warmup: nil
        )
        defer { noRuntime.cleanup() }
        noRuntime.model.models = ["synthetic-preview"]
        noRuntime.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        let defaultSuggestion = await noRuntime.model.completion(prefix: "Write tiny voice", after: "")
        XCTAssertEqual(defaultSuggestion?.text, "tinyVoice")
        XCTAssertTrue(noRuntime.model.localPreviewWarmupStatus.contains("фонові служби вимкнені"))

        let warmup = WarmupProbe()
        let gated = makeFixture(
            selectedModel: "synthetic-preview", autoLocal: true,
            installedModels: ["synthetic-preview"],
            warmup: { model, keepAlive in try await warmup.preload(model: model, keepAliveMinutes: keepAlive) }
        )
        defer { gated.cleanup() }
        gated.model.autocomplete.tinyVoiceBusy = { false }
        gated.model.models = ["synthetic-preview"]
        gated.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]

        gated.model.isAsking = true
        _ = await gated.model.completion(prefix: "Use tiny voice", after: "")
        XCTAssertTrue(warmup.calls.isEmpty, "Busy foreground work suppresses preloading")

        gated.model.isAsking = false
        gated.model.handleLocalPreviewMemoryPressure(.warning)
        _ = await gated.model.completion(prefix: "Use tiny voice", after: "")
        XCTAssertTrue(warmup.calls.isEmpty, "Memory pressure suppresses preloading")
        XCTAssertTrue(gated.model.localPreviewWarmupStatus.contains("нестачу пам’яті"))

        let autoOffProbe = WarmupProbe()
        let autoOff = makeFixture(
            selectedModel: "synthetic-preview", autoLocal: false, autoOnline: true,
            installedModels: ["synthetic-preview"],
            warmup: { model, keepAlive in try await autoOffProbe.preload(model: model, keepAliveMinutes: keepAlive) },
            automaticWriting: false
        )
        defer { autoOff.cleanup() }
        autoOff.model.autocomplete.tinyVoiceBusy = { false }
        autoOff.model.models = ["synthetic-preview"]
        autoOff.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        _ = await autoOff.model.completion(prefix: "Use tiny voice", after: "")
        XCTAssertTrue(autoOffProbe.calls.isEmpty, "Both automatic preview modes off must suppress preloading")
    }

    func testInternalWritingOnlyAutoModeWarmsOnlyInWritingAndCancelsOnToggleOrSectionExit() async {
        let warmup = WarmupProbe(blockedCallNumbers: [1])
        let fixture = makeFixture(
            selectedModel: "synthetic-preview", autoLocal: false,
            installedModels: ["synthetic-preview"],
            warmup: { model, keepAlive in try await warmup.preload(model: model, keepAliveMinutes: keepAlive) },
            automaticWriting: true
        )
        defer { fixture.cleanup() }
        fixture.model.models = ["synthetic-preview"]
        fixture.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        let fastRoute = fixture.model.assistant.shortRoute

        _ = await fixture.model.completion(prefix: "Write tiny voice", after: "")
        XCTAssertTrue(warmup.calls.isEmpty, "Internal writing auto must not load a model while browsing elsewhere")

        fixture.model.selectedSection = .writing
        let writingWarmupStarted = await waitUntil { warmup.calls.count == 1 }
        XCTAssertTrue(writingWarmupStarted, "Entering Writing with internal automatic suggestions enabled should schedule warmup")

        fixture.model.automaticWritingSuggestionsEnabled = false
        XCTAssertTrue(fixture.model.localPreviewWarmupStatus.contains("вимкнений"))
        warmup.release(1, with: .ready(model: "synthetic-preview", expiresAt: Date().addingTimeInterval(600)))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(fixture.model.localPreviewWarmupStatus.contains("Останній результат прогріву"),
                       "A late result after disabling writing auto must not be accepted")

        fixture.model.automaticWritingSuggestionsEnabled = true
        let reenabled = await waitUntil {
            warmup.calls.count == 2 && fixture.model.localPreviewWarmupStatus.contains("Останній результат прогріву")
        }
        XCTAssertTrue(reenabled, fixture.model.localPreviewWarmupStatus)
        fixture.model.selectedSection = .assistant
        XCTAssertTrue(fixture.model.localPreviewWarmupStatus.contains("вимкнений"),
                      "Leaving Writing with external preview off must cancel its local-only warmup")
        XCTAssertEqual(warmup.calls.count, 2)
        XCTAssertEqual(fixture.model.assistant.shortRoute, fastRoute)
    }

    func testChangingSelectedModelIgnoresStaleWarmupReceiptWithoutChangingFastRoute() async {
        let warmup = WarmupProbe(blockedCallNumbers: [1])
        let fixture = makeFixture(
            selectedModel: "preview-a", autoLocal: true,
            installedModels: ["preview-a", "preview-b", "preview-c"],
            warmup: { model, keepAlive in try await warmup.preload(model: model, keepAliveMinutes: keepAlive) }
        )
        defer { fixture.cleanup() }
        fixture.model.autocomplete.tinyVoiceBusy = { false }
        fixture.model.models = ["preview-a", "preview-b", "preview-c"]
        fixture.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]
        let fastRoute = fixture.model.assistant.shortRoute

        _ = await fixture.model.completion(prefix: "Use tiny voice", after: "")
        let firstStarted = await waitUntil { warmup.calls.map(\.model) == ["preview-a"] }
        XCTAssertTrue(firstStarted)

        fixture.model.selectedModel = "preview-b"
        fixture.model.selectedModel = "preview-c"
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(warmup.calls.map(\.model), ["preview-a"], "A replacement must wait for the canceled request to drain")
        XCTAssertEqual(warmup.activeCalls, 1)

        warmup.release(1, with: .ready(model: "preview-a", expiresAt: Date().addingTimeInterval(600)))
        let latestReady = await waitUntil {
            warmup.calls.map(\.model) == ["preview-a", "preview-c"]
                && fixture.model.localPreviewWarmupStatus.contains("preview-c")
                && fixture.model.localPreviewWarmupStatus.contains("Останній результат прогріву")
        }
        XCTAssertTrue(latestReady, fixture.model.localPreviewWarmupStatus)

        XCTAssertEqual(warmup.maximumConcurrentCalls, 1, "Canceled requests remain serialized until their callback returns")
        XCTAssertFalse(warmup.calls.map(\.model).contains("preview-b"), "Only the latest desired model should be queued")
        XCTAssertFalse(fixture.model.localPreviewWarmupStatus.contains("preview-a"), fixture.model.localPreviewWarmupStatus)
        XCTAssertEqual(fixture.model.assistant.shortRoute, fastRoute)
    }

    func testExpiredWarmupReceiptAllowsOneIdleRetryThenHonorsFailureCooldown() async {
        let clock = WarmupClock()
        let warmup = WarmupProbe()
        warmup.enqueue(.ready(model: "synthetic-preview", expiresAt: clock.now.addingTimeInterval(5)), for: "synthetic-preview")
        warmup.enqueue(.skipped(reason: "synthetic occupied runtime"), for: "synthetic-preview")
        let fixture = makeFixture(
            selectedModel: "synthetic-preview", autoLocal: true,
            installedModels: ["synthetic-preview"],
            warmup: { model, keepAlive in try await warmup.preload(model: model, keepAliveMinutes: keepAlive) },
            warmupClock: { clock.now }
        )
        defer { fixture.cleanup() }
        fixture.model.autocomplete.tinyVoiceBusy = { false }
        fixture.model.models = ["synthetic-preview"]
        fixture.model.dictionaryEntries = [DictionaryEntry(term: "tinyVoice", aliases: ["tiny voice"])]

        _ = await fixture.model.completion(prefix: "Use tiny voice", after: "")
        let firstReady = await waitUntil {
            warmup.calls.count == 1 && fixture.model.localPreviewWarmupStatus.contains("Останній результат прогріву")
        }
        XCTAssertTrue(firstReady)
        clock.advance(by: 6)

        _ = await fixture.model.completion(prefix: "Use tiny voice", after: "")
        let secondFinished = await waitUntil {
            warmup.calls.count == 2 && fixture.model.localPreviewWarmupStatus.contains("пропущено")
        }
        XCTAssertTrue(secondFinished, fixture.model.localPreviewWarmupStatus)
        _ = await fixture.model.completion(prefix: "Use tiny voice", after: "")
        XCTAssertEqual(warmup.calls.count, 2, "An immediate idle retry must respect the bounded failure cooldown")
    }

    private func makeFixture(
        selectedModel: String,
        autoLocal: Bool,
        autoOnline: Bool = false,
        installedModels: [String],
        warmup: BrainModel.LocalPreviewWarmupCallback?,
        automaticWriting: Bool = true,
        channelDiscovery: BrainModel.LocalModelChannelDiscovery? = nil,
        warmupClock: @escaping @MainActor () -> Date = { Date() }
    ) -> Fixture {
        let suite = "tinybrain-local-preview-warmup-" + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        preferences.set(autoLocal, forKey: "automaticExternalPreviewEnabled")
        preferences.set(autoOnline, forKey: "automaticOnlinePreviewEnabled")
        preferences.set(automaticWriting, forKey: "automaticWritingSuggestionsEnabled")
        preferences.set(selectedModel, forKey: "localModel")
        preferences.set("ollama:\(selectedModel)", forKey: "assistant.shortRoute")
        preferences.set("ollama:synthetic-smart-route", forKey: "assistant.replyRoute")
        preferences.set(10, forKey: "localKeepAliveMinutes")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-local-preview-warmup-" + UUID().uuidString)
        let model = BrainModel(
            dataRoot: root, preferences: preferences, startsServices: false,
            loadModels: { installedModels }, localPreviewWarmup: warmup,
            channelDiscovery: channelDiscovery, localPreviewClock: warmupClock
        )
        model.autocomplete.tinyVoiceBusy = { false }
        return Fixture(model: model, preferences: preferences, suite: suite, root: root)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }
}
