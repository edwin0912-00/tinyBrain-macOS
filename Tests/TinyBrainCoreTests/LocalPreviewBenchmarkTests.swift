import Foundation
import XCTest
@testable import TinyBrainCore

final class LocalPreviewBenchmarkTests: XCTestCase {
    func testLiveSyntheticLocalPreviewWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_LOCAL_PREVIEW"] == "1" else {
            throw XCTSkip("Explicit synthetic local-runtime latency benchmark only")
        }
        let model = ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_LOCAL_MODEL"] ?? "gemma4:e2b-it-qat"
        let warmupStartedAt = ProcessInfo.processInfo.systemUptime
        let warmup = try await LocalModelCoordinator.shared.preloadPreview(
            model: model,
            requireTrustedProcess: true
        )
        let warmupMilliseconds = Int((ProcessInfo.processInfo.systemUptime - warmupStartedAt) * 1_000)
        switch warmup {
        case .ready(let readyModel, let expiresAt, let loadDuration):
            let reportedLoad = loadDuration.map(String.init) ?? "not_reported"
            print("TINYBRAIN_LOCAL_PREWARM model=\(readyModel) outcome=ready elapsed_ms=\(warmupMilliseconds) expires_at=\(ISO8601DateFormatter().string(from: expiresAt)) load_duration_ns=\(reportedLoad)")
        case .skipped(let reason):
            print("TINYBRAIN_LOCAL_PREWARM model=\(model) outcome=skipped elapsed_ms=\(warmupMilliseconds) reason=\(reason)")
            throw XCTSkip("Local preview preload did not produce an exact ready receipt.")
        }

        let choice = ModelChoice(channel: .ollama, model: model, title: model)
        // Same synthetic payload as the selected Codex short-route benchmark.
        let prefix = "Сьогодні ми "
        for sample in ["first", "second"] {
            let start = ProcessInfo.processInfo.systemUptime
            let output = try await ModelChannels.generate(
                action: .complete, using: choice, before: prefix, after: "",
                context: "Синтетична зустріч про план.", sources: [], style: .short,
                requireTrustedProcess: true
            )
            let preview = CompletionBlocks.normalizeModelOutput(output, prefix: prefix, after: "")
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            print("TINYBRAIN_LOCAL_PREVIEW model=\(model) sample=\(sample) elapsed_ms=\(elapsed) usable=\(preview != nil)")
            XCTAssertNotNil(preview, "Returned text must be a usable continuation, not merely a successful model response")
        }
    }
}
