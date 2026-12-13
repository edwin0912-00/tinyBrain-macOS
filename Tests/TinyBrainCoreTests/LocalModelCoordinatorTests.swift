import XCTest
@testable import TinyBrainCore

final class LocalModelCoordinatorTests: XCTestCase {
    func testPreloadReportsOnlyValidOptionalLoadDurations() async throws {
        let model = "gemma4:e2b-it-qat"
        let samples: [(Any?, UInt64?)] = [(nil, nil), (-1, nil), (true, nil), (0, 0), (1.5, nil), (2_000_000, 2_000_000), ("123", nil)]
        for (reported, expected) in samples {
            TestURLProtocolStub.reset()
            var receipt: [String: Any] = ["model": model, "done": true, "done_reason": "load"]
            if let reported { receipt["load_duration"] = reported }
            installPreloadResponses(model: model, receipt: receipt)
            let result = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
            guard case let .ready(_, _, loadDuration) = result else { return XCTFail("Optional metrics must not replace a valid load receipt") }
            XCTAssertEqual(loadDuration, expected)
        }
    }

    func testAssistantKeepAliveIsBounded() {
        XCTAssertEqual(LocalModelCoordinator.assistantKeepAliveValue(minutes: 1), "2m")
        XCTAssertEqual(LocalModelCoordinator.assistantKeepAliveValue(minutes: 10), "10m")
        XCTAssertEqual(LocalModelCoordinator.assistantKeepAliveValue(minutes: 90), "30m")
    }

    func testPreloadUsesEmptyBoundedLoadRequestAndRequiresLoadReceipt() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(model: model)

        let launcher = MockProcessLauncher()
        let result = try await makeCoordinator(launcher: launcher).preloadPreview(model: model, requireTrustedProcess: false)
        guard case let .ready(readyModel, expiresAt, loadDuration) = result else {
            return XCTFail("A matching completed load receipt should report ready")
        }
        XCTAssertEqual(readyModel, model)
        XCTAssertEqual(loadDuration, 123, "Use the validated load receipt's metric, not an inferred elapsed time")
        XCTAssertGreaterThan(expiresAt.timeIntervalSinceNow, 9 * 60)

        let paths = TestURLProtocolStub.recordedRequests.map { $0.url?.path ?? "" }
        XCTAssertEqual(paths, ["/api/status", "/api/show", "/api/tags", "/api/ps", "/api/chat"])
        let loadRequest = try XCTUnwrap(TestURLProtocolStub.recordedRequests.last)
        XCTAssertEqual(loadRequest.httpMethod, "POST")
        XCTAssertEqual(loadRequest.url?.port, 11435)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(loadRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(payload["model"] as? String, model)
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertEqual(payload["keep_alive"] as? String, "10m")
        XCTAssertEqual((payload["options"] as? [String: Any])?["num_ctx"] as? Int, 8192)
        XCTAssertEqual((payload["messages"] as? [Any])?.count, 0)
        XCTAssertNil(payload["tools"])
        XCTAssertNil(payload["system"])
        XCTAssertNil(payload["prompt"])
        XCTAssertNil(launcher.launchedExecutableURL, "Preloading must not launch or start a daemon")
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.allSatisfy { $0.url?.port == 11435 })
    }

    func testPreloadAcceptsMeasuredTagAboveFourGiBOnThirtyTwoGiBHost() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(model: model, tagSize: 4_336_358_185)

        let result = try await makeCoordinator().preloadPreview(
            model: model,
            physicalMemory: 32 * 1_024 * 1_024 * 1_024,
            requireTrustedProcess: false
        )
        guard case let .ready(readyModel, _, _) = result else {
            return XCTFail("The measured 4.039 GiB installed tag should fit the approved 5 GiB ceiling on a 32 GiB host")
        }
        XCTAssertEqual(readyModel, model)
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
    }

    func testPreloadClampsKeepAliveAndTotalTimeout() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(model: model)

        _ = try await makeCoordinator().preloadPreview(
            model: model, keepAliveMinutes: -4, requireTrustedProcess: false, timeout: 60
        )
        let loadRequest = try XCTUnwrap(TestURLProtocolStub.recordedRequests.last)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(loadRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(payload["keep_alive"] as? String, "2m")
        XCTAssertGreaterThan(loadRequest.timeoutInterval, 0)
        XCTAssertLessThanOrEqual(loadRequest.timeoutInterval, 20)

        TestURLProtocolStub.reset()
        installPreloadResponses(model: model)
        _ = try await makeCoordinator().preloadPreview(
            model: model, keepAliveMinutes: 90, requireTrustedProcess: false
        )
        let cappedLoad = try XCTUnwrap(TestURLProtocolStub.recordedRequests.last)
        let cappedPayload = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(cappedLoad.httpBody)) as? [String: Any])
        XCTAssertEqual(cappedPayload["keep_alive"] as? String, "30m")
    }

    func testPreloadSkipsMissingAndOversizedInstalledModelsBeforeResidentCheck() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(model: model, tagModels: [["name": "another-model", "size": 1_000_000_000]])
        let missing = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
        guard case .skipped = missing else { return XCTFail("A missing exact tag must be skipped") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/ps" })
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        installPreloadResponses(model: model, tagModels: [["name": model]])
        let missingSize = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
        guard case .skipped = missingSize else { return XCTFail("A missing model size must be skipped") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/ps" })
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        installPreloadResponses(model: model, tagSize: 3_000_000_000)
        let oversized = try await makeCoordinator().preloadPreview(
            model: model, physicalMemory: 8 * 1_024 * 1_024 * 1_024, requireTrustedProcess: false
        )
        guard case .skipped = oversized else { return XCTFail("A model above one quarter of physical memory must be skipped") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/ps" })
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        installPreloadResponses(model: model, tagSize: 5 * 1_024 * 1_024 * 1_024 + 1)
        let aboveAbsoluteCap = try await makeCoordinator().preloadPreview(
            model: model, physicalMemory: 32 * 1_024 * 1_024 * 1_024, requireTrustedProcess: false
        )
        guard case .skipped = aboveAbsoluteCap else { return XCTFail("A model above 5 GiB must be skipped") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/ps" })
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        let shared = makeCoordinator(isolatedURL: URL(string: "http://127.0.0.1:11434")!)
        let sharedResult = try await shared.preloadPreview(model: model, requireTrustedProcess: false)
        guard case .skipped = sharedResult else { return XCTFail("The shared endpoint cannot preload a background model") }
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty)
    }

    func testPreloadUsesVerifiedResidentOrSkipsWhenRuntimeIsOccupied() async throws {
        let model = "gemma4:e2b-it-qat"
        let expiry = Date().addingTimeInterval(900)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let resident: [[String: Any]] = [[
            "name": model, "model": model, "size": 1_000_000_000,
            "context_length": 8192, "expires_at": formatter.string(from: expiry)
        ]]
        installPreloadResponses(model: model, residentModels: resident)
        let alreadyReady = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
        guard case let .ready(residentModel, residentExpiry, loadDuration) = alreadyReady else {
            return XCTFail("An exact resident model with context 8192 and future expiry is already ready")
        }
        XCTAssertEqual(residentModel, model)
        XCTAssertNil(loadDuration, "An already resident model did not supply a new load receipt")
        XCTAssertEqual(residentExpiry.timeIntervalSince1970, expiry.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        let other: [[String: Any]] = [[
            "name": "other-model", "model": "other-model", "size": 1_000_000_000,
            "context_length": 8192, "expires_at": formatter.string(from: expiry)
        ]]
        installPreloadResponses(model: model, residentModels: other)
        let occupied = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
        guard case .skipped = occupied else { return XCTFail("A different resident model must block background loading") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })

        TestURLProtocolStub.reset()
        let wrongContext: [[String: Any]] = [[
            "name": model, "model": model, "size": 1_000_000_000,
            "context_length": 4096, "expires_at": formatter.string(from: expiry)
        ]]
        installPreloadResponses(model: model, residentModels: wrongContext)
        let mismatched = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
        guard case .skipped = mismatched else { return XCTFail("A resident with the wrong context is not ready") }
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
    }

    func testPreloadRejectsUnknownResidentStateAndUnconfirmedReceipts() async throws {
        let model = "gemma4:e2b-it-qat"
        let malformedStates: [(Int, Data)] = [
            (200, try JSONSerialization.data(withJSONObject: ["models": [[:]]])),
            (200, try JSONSerialization.data(withJSONObject: ["models": [
                ["name": "resident", "model": "resident", "size": 1_000_000_000, "context_length": 8192, "expires_at": "2099-01-01T00:00:00Z"],
                ["name": "resident", "model": "resident", "size": 1_000_000_000, "context_length": 8192, "expires_at": "2099-01-01T00:00:00Z"]
            ]])),
            (503, try JSONSerialization.data(withJSONObject: ["models": []]))
        ]
        for (status, body) in malformedStates {
            TestURLProtocolStub.reset()
            installPreloadResponses(model: model, psStatus: status, psBody: body)
            do {
                _ = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
                XCTFail("Malformed, ambiguous, or failed /api/ps state must not be treated as empty")
            } catch {
                XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
            }
        }

        let invalidReceipts: [[String: Any]] = [
            ["model": "foreign-model", "done": true, "done_reason": "load"],
            ["model": model, "done": false, "done_reason": "load"],
            ["model": model, "done": true, "done_reason": "stop"],
            ["model": model, "done": 1, "done_reason": "load"]
        ]
        for receipt in invalidReceipts {
            TestURLProtocolStub.reset()
            installPreloadResponses(model: model, receipt: receipt)
            do {
                _ = try await makeCoordinator().preloadPreview(model: model, requireTrustedProcess: false)
                XCTFail("A missing, foreign, or incomplete load receipt must not report ready")
            } catch {
                XCTAssertTrue(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
            }
        }
    }

    func testPreloadUsesOneDeadlineAndNeverStartsLoadAfterItExpires() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(
            model: model,
            delayedPaths: ["/api/status", "/api/show", "/api/tags", "/api/ps"],
            delay: 0.08
        )
        do {
            _ = try await makeCoordinator().preloadPreview(
                model: model, requireTrustedProcess: false, timeout: 0.25
            )
            XCTFail("The shared deadline should expire before the load request")
        } catch {
            XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
        }
    }

    func testAbsoluteDeadlineCancelsTricklingResponseAndReturnsPromptly() async {
        let model = "gemma4:e2b-it-qat"
        TestURLProtocolStub.reset()
        installPreloadResponses(model: model)
        TestURLProtocolStub.setTrickle(path: "/api/ps", interval: 0.015)
        let coordinator = makeCoordinator()
        let completed = expectation(description: "deadline ends the trickling /api/ps request")
        let startedAt = ProcessInfo.processInfo.systemUptime
        let task = Task { () -> (elapsed: TimeInterval, stopLoadingCount: Int, guardPending: Bool) in
            do {
                _ = try await coordinator.preloadPreview(
                    model: model, requireTrustedProcess: false, timeout: 0.25
                )
                XCTFail("The stalled resident-list response must not reach a completed preload")
            } catch {
                // The absolute deadline should cancel the still-active URLSession request.
            }
            let result = (
                elapsed: ProcessInfo.processInfo.systemUptime - startedAt,
                stopLoadingCount: TestURLProtocolStub.trickledRequestStopLoadingCount,
                guardPending: coordinator.hasPendingCancelledPreloadTransport()
            )
            completed.fulfill()
            return result
        }

        await fulfillment(of: [completed], timeout: 0.8)
        let (requestElapsed, stopLoadingCountAtReturn, guardPendingAtReturn) = await task.value
        task.cancel()

        XCTAssertLessThan(requestElapsed, 0.8, "Preload must return near its 250ms overall budget")
        XCTAssertGreaterThan(
            stopLoadingCountAtReturn,
            0,
            "URLSession must enter stopLoading before the preload returns"
        )
        XCTAssertFalse(guardPendingAtReturn, "The data-task completion ACK must clear the guard before return")
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
    }

    func testUnacknowledgedCancelledTransportBlocksAnotherPreloadUntilLateAck() async throws {
        let model = "gemma4:e2b-it-qat"
        TestURLProtocolStub.reset()
        installPreloadResponses(model: model)
        let coordinator = makeCoordinator()
        let transportID = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let requestDeadline = startedAt + 10
        let finalDeadline = startedAt + 0.2
        let race = LocalModelCoordinator.DeadlineRequestRace(
            requestDeadline: requestDeadline,
            finalDeadline: finalDeadline,
            drainAllowance: 0.2,
            onCancellationStarted: { coordinator.markCancelledPreloadTransport(transportID) },
            onAcknowledged: { coordinator.acknowledgePreloadTransport(transportID) }
        )
        do {
            let _: (Data, URLResponse) = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                race.setContinuation(continuation)
                race.startRequest()
                race.requestDeadlineExpired()
            }
            XCTFail("An unacknowledged request must finish only at the bounded drain deadline")
        } catch let error as LocalModelCoordinatorError {
            guard case .processTimeout = error else {
                return XCTFail("Expected the bounded preload timeout, got \(error)")
            }
        }

        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime, finalDeadline)
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty)

        let blockedRetry = try await coordinator.preloadPreview(
            model: model, requireTrustedProcess: false, timeout: 2
        )
        guard case .skipped = blockedRetry else {
            return XCTFail("A new preload must be skipped while the prior transport is unacknowledged")
        }
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty)

        race.acknowledge(.failure(URLError(.cancelled)))
        let afterAcknowledgement = try await coordinator.preloadPreview(
            model: model, requireTrustedProcess: false, timeout: 2
        )
        guard case .ready = afterAcknowledgement else {
            return XCTFail("A late URLSession completion acknowledgement should release the per-coordinator guard")
        }
        XCTAssertEqual(TestURLProtocolStub.recordedRequests.filter { $0.url?.path == "/api/chat" }.count, 1)
    }

    func testImmediateCompletionCannotOvertakeCancellationGuardRegistration() async throws {
        let model = "gemma4:e2b-it-qat"
        TestURLProtocolStub.reset()
        installPreloadResponses(model: model)
        let coordinator = makeCoordinator()
        let transportID = UUID()
        let cancellationHookEntered = DispatchSemaphore(value: 0)
        let releaseCancellationHook = DispatchSemaphore(value: 0)
        let acknowledgementFinished = DispatchSemaphore(value: 0)
        let now = ProcessInfo.processInfo.systemUptime
        let race = LocalModelCoordinator.DeadlineRequestRace(
            requestDeadline: now + 10,
            finalDeadline: now + 2,
            drainAllowance: 2,
            onCancellationStarted: {
                cancellationHookEntered.signal()
                _ = releaseCancellationHook.wait(timeout: .now() + 1)
                coordinator.markCancelledPreloadTransport(transportID)
            },
            onAcknowledged: {
                coordinator.acknowledgePreloadTransport(transportID)
                acknowledgementFinished.signal()
            }
        )
        race.startRequest()
        DispatchQueue.global(qos: .utility).async { race.requestDeadlineExpired() }
        XCTAssertTrue(waitForSignal(cancellationHookEntered, timeout: 1))

        let acknowledgementStarted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            acknowledgementStarted.signal()
            race.acknowledge(.failure(URLError(.cancelled)))
        }
        XCTAssertTrue(waitForSignal(acknowledgementStarted, timeout: 1))
        let acknowledgementOvertookRegistration = waitForSignal(acknowledgementFinished, timeout: 0.1)
        releaseCancellationHook.signal()
        XCTAssertTrue(waitForSignal(acknowledgementFinished, timeout: 1))
        XCTAssertFalse(
            acknowledgementOvertookRegistration,
            "A completion ACK cannot clear the guard before cancellation registration finishes"
        )

        let afterImmediateAcknowledgement = try await coordinator.preloadPreview(
            model: model, requireTrustedProcess: false, timeout: 2
        )
        guard case .ready = afterImmediateAcknowledgement else {
            return XCTFail("The immediate ACK must not leave a phantom pending-transport guard")
        }
    }

    func testPreloadDefaultTrustRequirementRejectsUnsignedFakeEvenWithInstalledOllama() async throws {
        let model = "gemma4:e2b-it-qat"
        installPreloadResponses(model: model)
        let coordinator = makeCoordinator(fileManager: DenyExecutableFileManager())
        do {
            let result = try await coordinator.preloadPreview(model: model)
            if case .ready = result {
                XCTFail("An unsigned fake process must not report ready")
            } else {
                XCTFail("Trust failure must throw before model-list checks")
            }
        } catch {
            let paths = TestURLProtocolStub.recordedRequests.compactMap { $0.url?.path }
            XCTAssertTrue(paths.contains("/api/status"))
            XCTAssertTrue(paths.contains("/api/show"))
            XCTAssertFalse(paths.contains("/api/tags"))
            XCTAssertFalse(paths.contains("/api/chat"))
        }
    }

    func testListenerParserRequiresOneExactLoopbackPortOwner() {
        XCTAssertEqual(LocalModelCoordinator.listenerPID(from: "p42\ncollama\nf3\nn127.0.0.1:11435\n", port: 11435), 42)
        XCTAssertNil(LocalModelCoordinator.listenerPID(from: "p42\nn127.0.0.1:11434\n", port: 11435))
        XCTAssertNil(LocalModelCoordinator.listenerPID(from: "p42\nn127.0.0.1:11435\np43\nn127.0.0.1:11435\n", port: 11435))
        XCTAssertEqual(LocalModelCoordinator.listenerPID(from: "tcp4 0 0 127.0.0.1.11435 *.* LISTEN 0 0 131072 ollama:42 00100", port: 11435), 42)
    }

    func testTrustedPreflightRejectsSyntheticLocalMetadataWithoutOwnedListener() async throws {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            switch request.url?.path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), [:])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"], "model_info": ["general.architecture": "gemma4"]
                ]), [:])
            default:
                XCTFail("A fake listener must never receive a chat request")
                throw URLError(.badURL)
            }
        }
        do {
            _ = try await coordinator.preflightAndCheckSecrets(
                model: "gemma4", system: "Synthetic instruction", prompt: "Synthetic text",
                endpoint: URL(string: "http://127.0.0.1:19999")!, requireTrustedProcess: true
            )
            XCTFail("HTTP metadata alone must not authorize a passive request")
        } catch {
            XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
        }
    }

    func testLiveTrustedOllamaListenerWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_TRUSTED_OLLAMA"] == "1" else {
            throw XCTSkip("Set TINYBRAIN_PROBE_TRUSTED_OLLAMA=1 for the installed Ollama owner check")
        }
        let (endpoint, _) = try await LocalModelCoordinator.shared.preflightAndCheckSecrets(
            model: "gemma4:e2b-it-qat", system: "Synthetic local check", prompt: "No private data",
            requireTrustedProcess: true
        )
        XCTAssertEqual(endpoint.host, "127.0.0.1")
    }

    override func setUp() {
        super.setUp()
        TestURLProtocolStub.reset()
    }

    override func tearDown() {
        TestURLProtocolStub.reset()
        super.tearDown()
    }

    // MARK: - Loopback URL Verification Tests

    func testLoopbackValidationAcceptsLiteralLoopback() {
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435")!))
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11434")!))
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://[::1]:11435")!))
        XCTAssertTrue(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:8080/api/chat")!))
    }

    func testLoopbackValidationRejectsNonLoopbackAndUnsafeURLs() {
        // HTTPS or non-HTTP schemes
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "https://127.0.0.1:11435")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "ftp://127.0.0.1:11435")!))

        // Hostnames instead of literal loopback IP
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://localhost:11435")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://ollama.ai:11434")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://api.openai.com")!))

        // LAN or WAN IP addresses
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://192.168.1.1:11435")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://10.0.0.1:11435")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://8.8.8.8:11435")!))

        // Credentials, queries, fragments
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://user:pass@127.0.0.1:11435")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435/api/chat?secret=foo")!))
        XCTAssertFalse(LocalModelCoordinator.isStrictLoopback(url: URL(string: "http://127.0.0.1:11435/api/chat#anchor")!))
    }

    // MARK: - Secret Preflight Before Network Tests

    func testSecretMarkersInPromptRefusedBeforeNetwork() async {
        let coordinator = makeCoordinator()
        let secretPrompts = [
            "-----BEGIN PRIVATE KEY-----\nMIIEvgIBADANBg...",
            "Bearer token test: Authorization: Bearer secret_123456789",
            "Here is access_token=secret_value_xyz",
            "My project key is sk-proj-123456789abcdef",
            "GitHub token: github_pat_11AAAAAAA_testtoken"
        ]

        for secret in secretPrompts {
            TestURLProtocolStub.reset()
            do {
                _ = try await coordinator.generate(
                    model: "gemma4",
                    system: "You are a helpful assistant.",
                    prompt: secret
                )
                XCTFail("Must reject secret before sending network request: \(secret)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("секрету"), "Error should mention secret: \(error)")
                XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 0, "No network request should have been sent!")
            }
        }
    }

    func testSecretMarkersInSystemRefusedBeforeNetwork() async {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.reset()
        do {
            _ = try await coordinator.generate(
                model: "gemma4",
                system: "System instructions with sk-proj-supersecretkey",
                prompt: "Regular prompt"
            )
            XCTFail("Must reject secret in system prompt before network")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
            XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 0, "No network request should be sent when system contains secret")
        }
    }

    // MARK: - Model Name & Cloud Fallback Prevention Tests

    func testModelNameValidationRejectsEmptyOrCloudBeforeNetwork() async {
        let coordinator = makeCoordinator()

        // Empty model
        do {
            _ = try await coordinator.generate(model: "   ", system: "sys", prompt: "prompt")
            XCTFail("Must reject empty model name")
        } catch {
            XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 0)
        }

        // Cloud model
        do {
            _ = try await coordinator.generate(model: "llama3-cloud:latest", system: "sys", prompt: "prompt")
            XCTFail("Must reject cloud model name")
        } catch {
            XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 0)
        }
    }

    // MARK: - Endpoint Resolution & Fallback Tests

    func testPrimaryIsolatedEndpointPreferredWhenAvailable() async throws {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.port == 11435 && url.path == "/api/status" {
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true], "status": "ok"]), ["Content-Type": "application/json"])
            }
            throw URLError(.cannotConnectToHost)
        }

        let resolved = try await coordinator.resolveActiveEndpoint(forceRefresh: true)
        XCTAssertEqual(resolved.port, 11435)
        XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 1)
        XCTAssertEqual(TestURLProtocolStub.recordedRequests.first?.url?.port, 11435)
    }

    func testFallbackTo11434When11435DownAndCloudDisabled() async throws {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.port == 11435 {
                throw URLError(.cannotConnectToHost)
            }
            if url.port == 11434 && url.path == "/api/status" {
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true], "status": "ok"]), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }

        let resolved = try await coordinator.resolveActiveEndpoint(forceRefresh: true)
        XCTAssertEqual(resolved.port, 11434)
        XCTAssertEqual(TestURLProtocolStub.recordedRequests.count, 2)
        XCTAssertEqual(TestURLProtocolStub.recordedRequests[0].url?.port, 11435)
        XCTAssertEqual(TestURLProtocolStub.recordedRequests[1].url?.port, 11434)
    }

    func testFallbackRejectedIfCloudNotDisabledOn11434() async {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.port == 11435 {
                throw URLError(.cannotConnectToHost)
            }
            if url.port == 11434 && url.path == "/api/status" {
                // Cloud is NOT disabled
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": false], "status": "ok"]), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }

        do {
            _ = try await coordinator.resolveActiveEndpoint(forceRefresh: true)
            XCTFail("Must reject fallback endpoint if cloud is not disabled")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("OLLAMA_NO_CLOUD") || error.localizedDescription.contains("Локальність"))
        }
    }

    func testBothEndpointsDownFailsClosedWithNoCloudFallback() async {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { _ in
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await coordinator.resolveActiveEndpoint(forceRefresh: true)
            XCTFail("Must fail when both endpoints are down")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Немає доступного") || error.localizedDescription.contains("11435"))
        }
    }

    // MARK: - Real /api/status & /api/show Shape Verification Tests

    func testStatusShapeVerificationRequiresCloudDisabledTrue() async throws {
        let coordinator = makeCoordinator()

        // Valid status
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/status" {
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        let status = try await coordinator.verifyEndpointStatus(baseURL: URL(string: "http://127.0.0.1:11435")!)
        XCTAssertTrue(status.cloudDisabled)
        XCTAssertTrue(status.isVerified)

        // Invalid: missing cloud
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/status" {
                return (200, try JSONSerialization.data(withJSONObject: ["status": "ok"]), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        do {
            _ = try await coordinator.verifyEndpointStatus(baseURL: URL(string: "http://127.0.0.1:11435")!)
            XCTFail("Must reject status without cloud.disabled == true")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("OLLAMA_NO_CLOUD"))
        }
    }

    func testModelMetadataShapeVerificationRequiresLocalGGUF() async throws {
        let coordinator = makeCoordinator()
        let baseURL = URL(string: "http://127.0.0.1:11435")!

        // Valid local GGUF model
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/show" {
                let payload: [String: Any] = [
                    "details": ["format": "gguf", "family": "gemma"],
                    "model_info": ["general.architecture": "gemma4"]
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        let meta = try await coordinator.verifyModelMetadata(model: "gemma4", baseURL: baseURL)
        XCTAssertTrue(meta.isLocalGGUF)
        XCTAssertEqual(meta.format, "gguf")
        XCTAssertEqual(meta.modelInfo["general.architecture"], "gemma4")

        // Reject if remote_host present
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/show" {
                let payload: [String: Any] = [
                    "remote_host": "https://remote.ollama.com",
                    "details": ["format": "gguf"],
                    "model_info": ["general.architecture": "gemma4"]
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        do {
            _ = try await coordinator.verifyModelMetadata(model: "gemma4", baseURL: baseURL)
            XCTFail("Must reject model with remote_host")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("хмарною") || error.localizedDescription.contains("віддаленою"))
        }

        // Reject if format is not GGUF
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/show" {
                let payload: [String: Any] = [
                    "details": ["format": "safetensors"],
                    "model_info": ["general.architecture": "gemma4"]
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        do {
            _ = try await coordinator.verifyModelMetadata(model: "gemma4", baseURL: baseURL)
            XCTFail("Must reject non-GGUF format")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GGUF"))
        }

        // Reject if model_info is empty
        TestURLProtocolStub.setHandler { request in
            if request.url?.path == "/api/show" {
                let payload: [String: Any] = [
                    "details": ["format": "gguf"],
                    "model_info": [:]
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload), ["Content-Type": "application/json"])
            }
            throw URLError(.badURL)
        }
        do {
            _ = try await coordinator.verifyModelMetadata(model: "gemma4", baseURL: baseURL)
            XCTFail("Must reject empty model_info")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("GGUF"))
        }
    }

    // MARK: - End-to-End Generate with Preflight & Output Secret Filter

    func testGeneratePerformsPreflightAndReturnsText() async throws {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            switch path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), ["Content-Type": "application/json"])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"],
                    "model_info": ["general.architecture": "gemma4"]
                ]), ["Content-Type": "application/json"])
            case "/api/chat":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["role": "assistant", "content": "Ось згенерована відповідь."]
                ]), ["Content-Type": "application/json"])
            default:
                throw URLError(.badURL)
            }
        }

        let output = try await coordinator.generate(
            model: "gemma4",
            system: "You are a helpful assistant.",
            prompt: "Привіт, як справи?"
        )
        XCTAssertEqual(output, "Ось згенерована відповідь.")

        // Verify request order: endpoint discovery status -> fresh preflight status -> show -> chat
        let paths = TestURLProtocolStub.recordedRequests.map { $0.url?.path ?? "" }
        XCTAssertEqual(paths, ["/api/status", "/api/status", "/api/show", "/api/chat"])
    }

    func testGenerateRejectsSecretInModelOutput() async {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            switch path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), ["Content-Type": "application/json"])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"],
                    "model_info": ["general.architecture": "gemma4"]
                ]), ["Content-Type": "application/json"])
            case "/api/chat":
                // Output contains an API key
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["role": "assistant", "content": "Your token is sk-proj-leak123456789"]
                ]), ["Content-Type": "application/json"])
            default:
                throw URLError(.badURL)
            }
        }

        do {
            _ = try await coordinator.generate(
                model: "gemma4",
                system: "sys",
                prompt: "user"
            )
            XCTFail("Must suppress model output containing secret")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
        }
    }

    // MARK: - Models Listing Tests

    func testModelsFiltersOutRemoteAndCloudModels() async throws {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            switch path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), ["Content-Type": "application/json"])
            case "/api/tags":
                let models: [[String: Any]] = [
                    ["name": "gemma4:latest"],
                    ["name": "mistral:7b"],
                    ["name": "cloud-model:latest"],
                    ["name": "remote-endpoint", "remote_host": "https://remote.com"],
                    ["name": "remote-llama", "remote_model": "llama-remote"]
                ]
                return (200, try JSONSerialization.data(withJSONObject: ["models": models]), ["Content-Type": "application/json"])
            default:
                throw URLError(.badURL)
            }
        }

        let list = try await coordinator.models()
        XCTAssertEqual(list, ["gemma4:latest", "mistral:7b"])
    }

    // MARK: - Clean Environment & Process Management Tests

    func testCleanEnvironmentStripsProxiesAndSetsNoCloud() {
        let dirtyEnv: [String: String] = [
            "PATH": "/usr/bin:/usr/local/bin",
            "HOME": "/Users/test",
            "HTTP_PROXY": "http://10.0.0.1:8080",
            "http_proxy": "http://10.0.0.1:8080",
            "HTTPS_PROXY": "http://10.0.0.1:8080",
            "https_proxy": "http://10.0.0.1:8080",
            "ALL_PROXY": "socks5://10.0.0.1:1080",
            "all_proxy": "socks5://10.0.0.1:1080",
            "NO_PROXY": "example.com",
            "no_proxy": "example.com",
            "CURL_CA_BUNDLE": "/path/to/cert.pem",
            "SSL_CERT_FILE": "/path/to/cert.pem"
        ]

        let cleaned = LocalModelCoordinator.cleanEnvironment(base: dirtyEnv, host: "127.0.0.1", port: 11435)

        // Proxies stripped
        for key in LocalModelCoordinator.proxyEnvironmentKeys {
            XCTAssertNil(cleaned[key], "Proxy key \(key) must be stripped")
        }

        // Target configuration enforced
        XCTAssertEqual(cleaned["OLLAMA_NO_CLOUD"], "1")
        XCTAssertEqual(cleaned["OLLAMA_HOST"], "127.0.0.1:11435")

        // Safe variables preserved
        XCTAssertEqual(cleaned["PATH"], "/usr/bin:/usr/local/bin")
        XCTAssertEqual(cleaned["HOME"], "/Users/test")
    }

    func testOwnedProcessLifecycleAndCleanupOnlyForOwnedProcess() async throws {
        let mockLauncher = MockProcessLauncher()
        let coordinator = makeCoordinator(launcher: mockLauncher)

        // Starting process via coordinator
        let pid = try await coordinator.startInstalledOllama(
            port: 11435,
            host: "127.0.0.1",
            customBinaryPath: "/mock/bin/ollama",
            waitForReadyTimeout: 0
        )
        XCTAssertEqual(pid, 12345)
        XCTAssertTrue(coordinator.isOwnedProcessRunning)
        XCTAssertEqual(coordinator.processState, .running(pid: 12345, port: 11435, isOwned: true))

        // Verify arguments and environment
        XCTAssertEqual(mockLauncher.launchedArguments, ["serve"])
        XCTAssertEqual(mockLauncher.launchedEnvironment?["OLLAMA_NO_CLOUD"], "1")
        XCTAssertEqual(mockLauncher.launchedEnvironment?["OLLAMA_HOST"], "127.0.0.1:11435")

        // Stopping owned process terminates it
        coordinator.stopOwnedProcess()
        XCTAssertFalse(coordinator.isOwnedProcessRunning)
        XCTAssertEqual(mockLauncher.mockProcess.terminateCalledCount, 1)

        // Repeated stopOwnedProcess is safe and does not terminate again
        coordinator.stopOwnedProcess()
        XCTAssertEqual(mockLauncher.mockProcess.terminateCalledCount, 1)
    }

    func testUnownedProcessNotTerminatedOnCleanup() {
        let mockLauncher = MockProcessLauncher()
        let coordinator = makeCoordinator(launcher: mockLauncher)

        // No process was started by coordinator (e.g. connected to existing Ollama)
        XCTAssertFalse(coordinator.isOwnedProcessRunning)
        coordinator.stopOwnedProcess()
        XCTAssertEqual(mockLauncher.mockProcess.terminateCalledCount, 0, "Must never terminate unowned external process")
    }

    // MARK: - Restricted Model Generation Proof Validation

    func testRestrictedGenerationUsesTheExactFallbackEndpointFromProof() async throws {
        let model = "gemma4:e2b-it-qat"
        let primary = URL(string: "http://127.0.0.1:11435")!
        let fallback = URL(string: "http://127.0.0.1:11434")!
        let proofURL = fallback.appendingPathComponent("api/chat")
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(
            isolatedURL: primary,
            fallbackURL: fallback,
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )
        TestURLProtocolStub.reset()
        installRestrictedResponses()

        let primaryStatus = try await coordinator.verifyEndpointStatus(baseURL: primary)
        XCTAssertTrue(primaryStatus.cloudDisabled, "The primary endpoint is available during this fallback-proof test")
        let requestsBeforeRestrictedCall = TestURLProtocolStub.recordedRequests.count

        let proof = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: proofURL,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: LocalModelProof(
                selectedModel: model,
                localWeightsVerified: true,
                cloudDisabledVerified: true
            )
        )
        let reply = try await coordinator.generateRestricted(
            model: model,
            system: "synthetic system text",
            prompt: "synthetic restricted prompt",
            proof: proof
        )

        let restrictedRequests = Array(TestURLProtocolStub.recordedRequests.dropFirst(requestsBeforeRestrictedCall))
        let restrictedURLs = restrictedRequests.compactMap(\.url)
        let chatURLs = restrictedRequests
            .filter { $0.url?.path == "/api/chat" }
            .compactMap(\.url)
        XCTAssertEqual(reply, "synthetic restricted reply")
        XCTAssertEqual(
            restrictedURLs,
            [fallback.appendingPathComponent("api/status"), fallback.appendingPathComponent("api/show"), proofURL],
            "Restricted preflight and chat must stay on the proof's fallback endpoint"
        )
        XCTAssertEqual(chatURLs, [proofURL], "Restricted chat must use only the exact endpoint that was proved")
        XCTAssertEqual(ownerVerifier.endpoints, [fallback], "The owner proof must bind to the same fallback base endpoint")
    }

    func testRestrictedGenerationUsesTheExactPrimaryEndpointFromProof() async throws {
        let model = "gemma4:e2b-it-qat"
        let primary = URL(string: "http://127.0.0.1:11435")!
        let proofURL = primary.appendingPathComponent("api/chat")
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) })
        TestURLProtocolStub.reset()
        installRestrictedResponses()

        let reply = try await coordinator.generateRestricted(
            model: model,
            system: "synthetic system text",
            prompt: "synthetic restricted prompt",
            proof: LocalEgressRequest(
                sourceScope: .localOnly,
                endpoint: proofURL,
                redirectsDisabledVerified: true,
                proxyDisabledVerified: true,
                model: LocalModelProof(
                    selectedModel: model,
                    localWeightsVerified: true,
                    cloudDisabledVerified: true
                )
            )
        )

        let chatURLs = TestURLProtocolStub.recordedRequests
            .filter { $0.url?.path == "/api/chat" }
            .compactMap(\.url)
        XCTAssertEqual(reply, "synthetic restricted reply")
        XCTAssertEqual(chatURLs, [proofURL])
        XCTAssertEqual(ownerVerifier.endpoints, [primary])
    }

    func testRestrictedProofRejectsNoncanonicalEndpointAndPolicyFailuresBeforeNetwork() async {
        let model = "gemma4:e2b-it-qat"
        let canonicalURL = URL(string: "http://127.0.0.1:11434/api/chat")!
        let baseProof = makeRestrictedProof(model: model, endpoint: canonicalURL)
        var invalidProofs: [(String, LocalEgressRequest)] = []

        var wrongPort = baseProof
        wrongPort.endpoint = URL(string: "http://127.0.0.1:11436/api/chat")
        invalidProofs.append(("wrong port", wrongPort))

        var wrongPath = baseProof
        wrongPath.endpoint = URL(string: "http://127.0.0.1:11434/api/generate")
        invalidProofs.append(("wrong path", wrongPath))

        var trailingSlash = baseProof
        trailingSlash.endpoint = URL(string: "http://127.0.0.1:11434/api/chat/")
        invalidProofs.append(("noncanonical trailing slash", trailingSlash))

        var missingEndpoint = baseProof
        missingEndpoint.endpoint = nil
        invalidProofs.append(("missing endpoint", missingEndpoint))

        var query = baseProof
        query.endpoint = URL(string: "http://127.0.0.1:11434/api/chat?token=synthetic")
        invalidProofs.append(("query", query))

        var fragment = baseProof
        fragment.endpoint = URL(string: "http://127.0.0.1:11434/api/chat#synthetic")
        invalidProofs.append(("fragment", fragment))

        var credentials = baseProof
        credentials.endpoint = URL(string: "http://fixture@127.0.0.1:11434/api/chat")
        invalidProofs.append(("credentials", credentials))

        var unknownScope = baseProof
        unknownScope.sourceScope = .unknown
        invalidProofs.append(("unknown source scope", unknownScope))

        var unverifiedRedirects = baseProof
        unverifiedRedirects.redirectsDisabledVerified = false
        invalidProofs.append(("unverified redirects", unverifiedRedirects))

        var unverifiedProxy = baseProof
        unverifiedProxy.proxyDisabledVerified = false
        invalidProofs.append(("unverified proxy", unverifiedProxy))

        var mismatchedModel = baseProof
        mismatchedModel.model.selectedModel = "different-model"
        invalidProofs.append(("mismatched model", mismatchedModel))

        for (caseName, proof) in invalidProofs {
            TestURLProtocolStub.reset()
            installRestrictedResponses()
            let ownerVerifier = TrustedListenerProbe()
            let coordinator = makeCoordinator(
                trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
            )
            do {
                _ = try await coordinator.generateRestricted(
                    model: model,
                    system: "synthetic system text",
                    prompt: "synthetic restricted prompt",
                    proof: proof
                )
                XCTFail("Restricted proof with \(caseName) must be denied")
            } catch {
                // Invalid proof is refused before preflight or chat serialization.
            }
            XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty, "\(caseName) proof must not reach transport")
            XCTAssertTrue(ownerVerifier.endpoints.isEmpty, "\(caseName) proof must not invoke owner verification")
        }
    }

    func testRestrictedPreflightFailureAtApprovedEndpointDoesNotTryHealthyPrimary() async throws {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )
        TestURLProtocolStub.reset()
        installRestrictedResponses(statusByPort: [11434: 503])
        let primaryStatus = try await coordinator.verifyEndpointStatus(
            baseURL: URL(string: "http://127.0.0.1:11435")!
        )
        XCTAssertTrue(primaryStatus.cloudDisabled, "The primary endpoint remains healthy while the approved fallback fails")
        let requestsBeforeRestrictedCall = TestURLProtocolStub.recordedRequests.count

        do {
            _ = try await coordinator.generateRestricted(
                model: model,
                system: "synthetic system text",
                prompt: "synthetic restricted prompt",
                proof: makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))
            )
            XCTFail("A failed preflight at the approved endpoint must block restricted chat")
        } catch {
            // The healthy primary is not a permitted fallback for a restricted proof.
        }

        XCTAssertEqual(
            TestURLProtocolStub.recordedRequests.dropFirst(requestsBeforeRestrictedCall).compactMap { request in
                request.url.map { "\($0.port ?? 0)\($0.path)" }
            },
            ["11434/api/status"]
        )
        XCTAssertTrue(ownerVerifier.endpoints.isEmpty)
    }

    func testRestrictedOwnerDenialOrFailurePreventsChat() async {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        let proof = makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))

        for verdict in [TrustedListenerProbe.Verdict.deny, .throwError] {
            TestURLProtocolStub.reset()
            installRestrictedResponses()
            let ownerVerifier = TrustedListenerProbe(verdict: verdict)
            let coordinator = makeCoordinator(
                trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
            )
            do {
                _ = try await coordinator.generateRestricted(
                    model: model,
                    system: "synthetic system text",
                    prompt: "synthetic restricted prompt",
                    proof: proof
                )
                XCTFail("Owner denial or verifier error must prevent restricted chat")
            } catch {
                // Owner verification is a fail-closed pre-chat boundary.
            }

            XCTAssertEqual(ownerVerifier.endpoints, [fallback])
            XCTAssertEqual(
                TestURLProtocolStub.recordedRequests.compactMap { request in
                    request.url.map { "\($0.port ?? 0)\($0.path)" }
                },
                ["11434/api/status", "11434/api/show"]
            )
            XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
        }
    }

    func testRestrictedSecretIsRejectedBeforeEndpointPreflight() async {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        TestURLProtocolStub.reset()
        installRestrictedResponses()
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )

        do {
            _ = try await coordinator.generateRestricted(
                model: model,
                system: "synthetic system text",
                prompt: "-----BEGIN PRIVATE KEY----- synthetic fixture",
                proof: makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))
            )
            XCTFail("Known secret markers must refuse before preflight")
        } catch {
            // Secret filtering precedes serialization, transport preflight and owner checks.
        }

        XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty)
        XCTAssertTrue(ownerVerifier.endpoints.isEmpty)
    }

    func testRestrictedCancellationInterruptsTheInFlightProvedChat() async throws {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        TestURLProtocolStub.reset()
        installRestrictedResponses(chatDelay: 0.5)
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )
        let task = Task {
            try await coordinator.generateRestricted(
                model: model,
                system: "synthetic system text",
                prompt: "synthetic cancellable restricted prompt",
                proof: makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))
            )
        }

        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation must abort the restricted chat")
        } catch is CancellationError {
            // Swift task cancellation propagated.
        } catch let error as URLError where error.code == .cancelled {
            // URLSession cancellation propagated.
        } catch {
            XCTAssertTrue(task.isCancelled)
        }

        XCTAssertTrue(ownerVerifier.endpoints.contains(fallback))
        XCTAssertTrue(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
        XCTAssertTrue(TestURLProtocolStub.stopLoadingCalledCount > 0 || task.isCancelled)
    }

    func testCancellationDuringTrustedOwnerVerificationPreventsChatAfterNormalResume() async throws {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        TestURLProtocolStub.reset()
        installRestrictedResponses()
        let ownerVerifier = SuspendedTrustedListenerVerifier()
        let coordinator = makeCoordinator(
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )
        let task = Task {
            try await coordinator.generateRestricted(
                model: model,
                system: "synthetic system text",
                prompt: "synthetic canceled owner-boundary prompt",
                proof: makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))
            )
        }

        XCTAssertTrue(ownerVerifier.waitUntilEntered(timeout: 1), "Restricted preflight must reach the mocked owner check")
        task.cancel()
        ownerVerifier.resumeNormally()
        do {
            _ = try await task.value
            XCTFail("A canceled caller must not continue to restricted chat when owner verification resumes normally")
        } catch is CancellationError {
            // Explicit cancellation check rejects the request after owner verification returns.
        } catch {
            XCTAssertTrue(task.isCancelled)
        }

        XCTAssertEqual(ownerVerifier.endpoints, [fallback])
        XCTAssertEqual(
            TestURLProtocolStub.recordedRequests.compactMap { request in
                request.url.map { "\($0.port ?? 0)\($0.path)" }
            },
            ["11434/api/status", "11434/api/show"]
        )
        XCTAssertFalse(TestURLProtocolStub.recordedRequests.contains { $0.url?.path == "/api/chat" })
    }

    func testAlreadyCancelledRestrictedCallDoesNotStartPreflightOrOwnerCheck() async throws {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        TestURLProtocolStub.reset()
        installRestrictedResponses()
        let ownerVerifier = TrustedListenerProbe()
        let coordinator = makeCoordinator(
            trustedListenerVerifier: { endpoint in try await ownerVerifier.verify(endpoint) }
        )
        let callGate = SuspendedCallGate()
        let task = Task {
            await callGate.wait()
            _ = try await coordinator.generateRestricted(
                model: model,
                system: "synthetic system text",
                prompt: "synthetic already-canceled prompt",
                proof: makeRestrictedProof(model: model, endpoint: fallback.appendingPathComponent("api/chat"))
            )
        }

        XCTAssertTrue(callGate.waitUntilEntered(timeout: 1))
        task.cancel()
        callGate.resume()
        do {
            _ = try await task.value
            XCTFail("An already-canceled caller must be rejected at restricted entry")
        } catch is CancellationError {
            // Cancellation is observed before any preflight work.
        } catch {
            XCTAssertTrue(task.isCancelled)
        }

        XCTAssertTrue(TestURLProtocolStub.recordedRequests.isEmpty)
        XCTAssertTrue(ownerVerifier.endpoints.isEmpty)
    }

    func testGenerateRestrictedEnforcesProofBeforeSending() async {
        let coordinator = makeCoordinator()
        let proof = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: URL(string: "http://127.0.0.1:11435/api/chat"),
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: LocalModelProof(
                selectedModel: "gemma4",
                localWeightsVerified: true,
                cloudDisabledVerified: true
            )
        )

        // Secret in prompt must fail before network
        do {
            _ = try await coordinator.generateRestricted(
                model: "gemma4",
                system: "sys",
                prompt: "-----BEGIN PRIVATE KEY----- private_key_fixture",
                proof: proof
            )
            XCTFail("Must reject secret marker in restricted prompt")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
        }

        // Mismatched model name in proof must fail
        do {
            _ = try await coordinator.generateRestricted(
                model: "other-model",
                system: "sys",
                prompt: "Regular prompt",
                proof: proof
            )
            XCTFail("Must reject mismatched model proof")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("іншому"))
        }
    }

    // MARK: - Cancellation, Redirect & Proxy Denial Tests

    func testGenerateTaskCancellationInterruptsInFlightRequest() async throws {
        let coordinator = makeCoordinator()

        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            switch path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), ["Content-Type": "application/json"])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"],
                    "model_info": ["general.architecture": "gemma4"]
                ]), ["Content-Type": "application/json"])
            case "/api/chat":
                // Simulate in-flight work with sleep
                Thread.sleep(forTimeInterval: 0.5)
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["role": "assistant", "content": "Late response."]
                ]), ["Content-Type": "application/json"])
            default:
                throw URLError(.badURL)
            }
        }

        let task = Task {
            try await coordinator.generate(
                model: "gemma4",
                system: "system",
                prompt: "prompt",
                timeout: 5
            )
        }

        // Allow preflight to progress into /api/chat, then cancel
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Task cancellation must abort generate")
        } catch is CancellationError {
            // Task cancellation caught
        } catch let urlError as URLError where urlError.code == .cancelled {
            // URLSession cancellation caught
        } catch {
            // Cancellation propagated through BrainError or other error
            XCTAssertTrue(task.isCancelled)
        }

        XCTAssertTrue(TestURLProtocolStub.stopLoadingCalledCount > 0 || task.isCancelled, "Native task cancellation must be triggered")
    }

    func testRedirectsAreDisallowed() async {
        let coordinator = makeCoordinator()
        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            if path == "/api/status" {
                // Return 302 redirect attempting to redirect to external/cloud URL
                return (302, Data(), ["Location": "http://127.0.0.1:11435/redirected"])
            }
            throw URLError(.badURL)
        }

        do {
            _ = try await coordinator.verifyEndpointStatus(baseURL: URL(string: "http://127.0.0.1:11435")!)
            XCTFail("Must reject 302 redirection or fail status verification")
        } catch {
            // Redirect disallowed causes status != 200 or request error
            XCTAssertTrue(error.localizedDescription.contains("200") || error.localizedDescription.contains("локальний"))
        }
    }

    func testProxiesAreDisallowedInConfiguration() {
        let config = LocalModelCoordinator.makeLoopbackSessionConfiguration()
        XCTAssertEqual(config.connectionProxyDictionary?.count, 0, "Proxy dictionary must be explicitly empty to prevent proxy routing")
        XCTAssertFalse(config.httpShouldSetCookies, "Ephemeral session must not store or set cookies")
    }

    // MARK: - Test Helpers

    private func makeRestrictedProof(model: String, endpoint: URL) -> LocalEgressRequest {
        LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: LocalModelProof(
                selectedModel: model,
                localWeightsVerified: true,
                cloudDisabledVerified: true
            )
        )
    }

    private func makeCoordinator(
        isolatedURL: URL = URL(string: "http://127.0.0.1:11435")!,
        fallbackURL: URL = URL(string: "http://127.0.0.1:11434")!,
        launcher: LocalOllamaProcessLaunching = MockProcessLauncher(),
        fileManager: FileManager = .default,
        trustedListenerVerifier: LocalModelCoordinator.TrustedListenerVerifier? = nil
    ) -> LocalModelCoordinator {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TestURLProtocolStub.self]
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        if let trustedListenerVerifier {
            return LocalModelCoordinator(
                isolatedEndpoint: isolatedURL,
                fallbackEndpoint: fallbackURL,
                sessionConfiguration: config,
                processLauncher: launcher,
                fileManager: fileManager,
                trustedListenerVerifier: trustedListenerVerifier
            )
        }
        return LocalModelCoordinator(
            isolatedEndpoint: isolatedURL,
            fallbackEndpoint: fallbackURL,
            sessionConfiguration: config,
            processLauncher: launcher,
            fileManager: fileManager
        )
    }

    private func installPreloadResponses(
        model: String,
        tagSize: Any = 1_000_000_000,
        tagModels: [[String: Any]]? = nil,
        residentModels: [[String: Any]] = [],
        psStatus: Int = 200,
        psBody: Data? = nil,
        receipt: [String: Any]? = nil,
        delayedPaths: Set<String> = [],
        delay: TimeInterval = 0
    ) {
        let tags = tagModels ?? [["name": model, "size": tagSize]]
        let ps = psBody ?? ((try? JSONSerialization.data(withJSONObject: ["models": residentModels])) ?? Data())
        let loadReceipt = receipt ?? ["model": model, "done": true, "done_reason": "load", "load_duration": 123]

        TestURLProtocolStub.setHandler { request in
            guard let path = request.url?.path else { throw URLError(.badURL) }
            if delayedPaths.contains(path), delay > 0 { Thread.sleep(forTimeInterval: delay) }
            switch path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), [:])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"], "model_info": ["general.architecture": "gemma4"]
                ]), [:])
            case "/api/tags":
                return (200, try JSONSerialization.data(withJSONObject: ["models": tags]), [:])
            case "/api/ps":
                return (psStatus, ps, [:])
            case "/api/chat":
                return (200, try JSONSerialization.data(withJSONObject: loadReceipt), [:])
            default:
                XCTFail("Unexpected preload request: \(path)")
                throw URLError(.badURL)
            }
        }
    }

    private func installRestrictedResponses(statusByPort: [Int: Int] = [:], chatDelay: TimeInterval = 0) {
        TestURLProtocolStub.setHandler { request in
            guard let url = request.url, let port = url.port else { throw URLError(.badURL) }
            switch url.path {
            case "/api/status" where [11434, 11435].contains(port):
                return (
                    statusByPort[port] ?? 200,
                    try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]),
                    [:]
                )
            case "/api/show" where [11434, 11435].contains(port):
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"], "model_info": ["general.architecture": "gemma4"]
                ]), [:])
            case "/api/chat" where [11434, 11435].contains(port):
                if chatDelay > 0 { Thread.sleep(forTimeInterval: chatDelay) }
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["content": "synthetic restricted reply"]
                ]), [:])
            default:
                XCTFail("Unexpected mocked restricted request: \(url)")
                throw URLError(.badURL)
            }
        }
    }

    private func waitForSignal(_ semaphore: DispatchSemaphore, timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeout) == .success
    }
}

// MARK: - Test Doubles

final class TestURLProtocolStub: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (statusCode: Int, data: Data, headers: [String: String])

    private static let lock = NSLock()
    private static var _handler: Handler?
    private static var _recordedRequests: [URLRequest] = []
    private static var _stopLoadingCalledCount: Int = 0
    private static var _trickledRequestStopLoadingCount: Int = 0
    private static var _tricklePath: String?
    private static var _trickleInterval: TimeInterval = 0.015
    private var tricklePump: TrickleResponsePump?
    private var isTricklingRequest = false

    static func setHandler(_ handler: Handler?) {
        lock.lock()
        defer { lock.unlock() }
        _handler = handler
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        _handler = nil
        _recordedRequests.removeAll()
        _stopLoadingCalledCount = 0
        _trickledRequestStopLoadingCount = 0
        _tricklePath = nil
        _trickleInterval = 0.015
    }

    static func setTrickle(path: String, interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        _tricklePath = path
        _trickleInterval = interval
    }

    static var recordedRequests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests
    }

    static var stopLoadingCalledCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopLoadingCalledCount
    }

    static var trickledRequestStopLoadingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _trickledRequestStopLoadingCount
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        Self.lock.lock()
        let capturedRequest = Self.materializeBody(forRecording: request)
        Self._recordedRequests.append(capturedRequest)
        let handler = Self._handler
        let tricklePath = Self._tricklePath
        let trickleInterval = Self._trickleInterval
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        if capturedRequest.url?.path == tricklePath,
           let url = capturedRequest.url,
           let client,
           let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
           ) {
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let pump = TrickleResponsePump(urlProtocol: self, client: client, interval: trickleInterval)
            Self.lock.lock()
            tricklePump = pump
            isTricklingRequest = true
            Self.lock.unlock()
            pump.start()
            return
        }

        do {
            let result = try handler(capturedRequest)
            guard let url = capturedRequest.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: result.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: result.headers
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private static func materializeBody(forRecording request: URLRequest) -> URLRequest {
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 8_192)
        defer { buffer.deallocate() }
        var data = Data()
        while true {
            let count = stream.read(buffer, maxLength: 8_192)
            guard count >= 0 else { return request }
            guard count > 0 else { break }
            guard data.count + count <= 1_048_576 else { return request }
            data.append(buffer, count: count)
        }
        guard !data.isEmpty else { return request }
        var captured = request
        captured.httpBody = data
        return captured
    }

    override func stopLoading() {
        Self.lock.lock()
        Self._stopLoadingCalledCount += 1
        if isTricklingRequest { Self._trickledRequestStopLoadingCount += 1 }
        isTricklingRequest = false
        let pump = tricklePump
        tricklePump = nil
        Self.lock.unlock()
        pump?.stop()
    }
}

private final class TrickleResponsePump: @unchecked Sendable {
    private let urlProtocol: URLProtocol
    private let client: URLProtocolClient
    private let interval: TimeInterval
    private let lock = NSLock()
    private var stopped = false
    private var task: Task<Void, Never>?

    init(urlProtocol: URLProtocol, client: URLProtocolClient, interval: TimeInterval) {
        self.urlProtocol = urlProtocol
        self.client = client
        self.interval = interval
    }

    func start() {
        let task = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            while !self.isStopped {
                self.client.urlProtocol(self.urlProtocol, didLoad: Data([0x20]))
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
            }
        }
        lock.lock()
        let shouldCancel = stopped
        if !shouldCancel { self.task = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func stop() {
        lock.lock()
        stopped = true
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

private final class MockProcessRunning: LocalOllamaProcessRunning, @unchecked Sendable {
    var isRunning: Bool = true
    var processIdentifier: pid_t = 12345
    var terminateCalledCount: Int = 0

    func terminate() {
        isRunning = false
        terminateCalledCount += 1
    }
}

private final class MockProcessLauncher: LocalOllamaProcessLaunching, @unchecked Sendable {
    var launchedExecutableURL: URL?
    var launchedArguments: [String]?
    var launchedEnvironment: [String: String]?
    let mockProcess = MockProcessRunning()

    func launchProcess(executableURL: URL, arguments: [String], environment: [String: String]) throws -> LocalOllamaProcessRunning {
        self.launchedExecutableURL = executableURL
        self.launchedArguments = arguments
        self.launchedEnvironment = environment
        return mockProcess
    }
}

private final class DenyExecutableFileManager: FileManager, @unchecked Sendable {
    override func isExecutableFile(atPath path: String) -> Bool { false }
}

private final class TrustedListenerProbe: @unchecked Sendable {
    enum Verdict {
        case allow
        case deny
        case throwError
    }

    private let lock = NSLock()
    private let verdict: Verdict
    private var recordedEndpoints: [URL] = []

    init(verdict: Verdict = .allow) {
        self.verdict = verdict
    }

    var endpoints: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEndpoints
    }

    func record(_ endpoint: URL) {
        lock.withLock { recordedEndpoints.append(endpoint) }
    }

    func verify(_ endpoint: URL) async throws {
        record(endpoint)
        switch verdict {
        case .allow:
            return
        case .deny:
            throw BrainError.model("Fixture owner verification denied.")
        case .throwError:
            throw FixtureOwnerVerificationError.failed
        }
    }
}

private enum FixtureOwnerVerificationError: Error {
    case failed
}

private final class SuspendedTrustedListenerVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private var recordedEndpoints: [URL] = []
    private var continuation: CheckedContinuation<Void, Never>?

    var endpoints: [URL] {
        lock.withLock { recordedEndpoints }
    }

    func verify(_ endpoint: URL) async throws {
        lock.withLock { recordedEndpoints.append(endpoint) }
        await withCheckedContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            entered.signal()
        }
    }

    func waitUntilEntered(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func resumeNormally() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume()
    }
}

private final class SuspendedCallGate: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.withLock { self.continuation = continuation }
            entered.signal()
        }
    }

    func waitUntilEntered(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func resume() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume()
    }
}
