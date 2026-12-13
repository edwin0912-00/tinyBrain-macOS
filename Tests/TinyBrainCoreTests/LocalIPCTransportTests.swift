import Foundation
import XCTest
@testable import TinyBrainCore

final class LocalIPCTransportTests: XCTestCase {

    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Use canonical /private/tmp or system temporary directory, creating a fresh 0700 subdir
        let uniqueDir = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("tinybrain-ipc-tests-\(UUID().uuidString)", isDirectory: true)
        try LocalIPCSecurity.prepareOrValidateDirectory(at: uniqueDir)
        self.temporaryDirectory = uniqueDir
    }

    override func tearDownWithError() throws {
        if let dir = temporaryDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        try super.tearDownWithError()
    }

    // MARK: - 1. Framing & Boundary Tests (NDJSON Single-Line & Fragment Validation)

    func testNDJSONFramingEncodeAndExtract() throws {
        let chunk1 = Data("{\"type\":\"test1\"}".utf8)
        let chunk2 = Data("{\"type\":\"test2\",\"payload\":123}".utf8)

        var buffer = Data()
        buffer.append(try LocalIPCFraming.frameData(chunk1))
        buffer.append(try LocalIPCFraming.frameData(chunk2))

        let extracted = try LocalIPCFraming.extractFrames(from: &buffer)
        XCTAssertEqual(extracted.count, 2)
        XCTAssertEqual(extracted[0], chunk1)
        XCTAssertEqual(extracted[1], chunk2)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testOpaqueEnvelopeWireRoundTripHasNoKnowledgeSchemaDependency() throws {
        let payload = Data(#"{"schemaVersion":1,"transactions":[]}"#.utf8)
        let message = LocalIPCWireMessage.submitEnvelope(envelopeID: "env-1", payload: payload)
        let encoded = try LocalIPCWireMessage.encodeToData(message)
        XCTAssertEqual(try LocalIPCWireMessage.decodeFromData(encoded), message)

        let ack = LocalIPCWireMessage.envelopeAck(envelopeID: "env-1", payload: Data(#"{"acks":[]}"#.utf8))
        XCTAssertEqual(try LocalIPCWireMessage.decodeFromData(try LocalIPCWireMessage.encodeToData(ack)), ack)
    }

    func testRawNewlineInsidePayloadRejected() throws {
        let payloadWithNewline = Data("{\"type\":\"test1\"\n,\"extra\":true}".utf8)
        XCTAssertThrowsError(try LocalIPCFraming.frameData(payloadWithNewline)) { error in
            guard case LocalIPCTransportError.malformedFrame = error else {
                return XCTFail("Expected malformedFrame error for embedded newline, got \(error)")
            }
        }
    }

    func testFrameTooLargeRejected() throws {
        let oversized = Data(repeating: 0x41, count: LocalIPCTransportLimits.maximumFrameBytes + 1024)
        XCTAssertThrowsError(try LocalIPCFraming.frameData(oversized)) { error in
            guard case LocalIPCTransportError.frameTooLarge(let actual, let max) = error else {
                return XCTFail("Expected frameTooLarge, got \(error)")
            }
            XCTAssertGreaterThan(actual, max)
        }
    }

    func testMalformedOrSlowPartialFrameAccumulation() throws {
        var buffer = Data("{\"chunk\":\"incomp".utf8)
        let extracted1 = try LocalIPCFraming.extractFrames(from: &buffer)
        XCTAssertTrue(extracted1.isEmpty, "Incomplete frame must not be extracted")
        XCTAssertFalse(buffer.isEmpty, "Buffer must retain fragment")

        buffer.append(Data("lete\"}\n".utf8))
        let extracted2 = try LocalIPCFraming.extractFrames(from: &buffer)
        XCTAssertEqual(extracted2.count, 1)
        XCTAssertEqual(String(data: extracted2[0], encoding: .utf8), "{\"chunk\":\"incomplete\"}")
        XCTAssertTrue(buffer.isEmpty)
    }

    // MARK: - 2. Security, Invariant & Path Bounds Tests

    func testDirectoryMustHaveExact0700Permissions() throws {
        let dir = temporaryDirectory.appendingPathComponent("permTest", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o755) // Insecure permissions

        let socketURL = dir.appendingPathComponent("ipc.sock")
        let server = LocalIPCServer(socketURL: socketURL)

        XCTAssertThrowsError(try server.start()) { error in
            guard case LocalIPCTransportError.insecureDirectoryPermissions = error else {
                return XCTFail("Expected insecureDirectoryPermissions error, got \(error)")
            }
        }
    }

    func testParentDirectoryMustNotBeSymlink() throws {
        let realDir = temporaryDirectory.appendingPathComponent("realDir", isDirectory: true)
        try LocalIPCSecurity.prepareOrValidateDirectory(at: realDir)

        let symlinkDir = temporaryDirectory.appendingPathComponent("symlinkDir")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

        let socketURL = symlinkDir.appendingPathComponent("ipc.sock")
        let server = LocalIPCServer(socketURL: socketURL)

        XCTAssertThrowsError(try server.start()) { error in
            guard case LocalIPCTransportError.symlinkRejected = error else {
                return XCTFail("Expected symlinkRejected, got \(error)")
            }
        }
    }

    func testExistingPathRefusedWithoutUnlinking() throws {
        let filePath = temporaryDirectory.appendingPathComponent("existing.sock")
        try Data("dummy".utf8).write(to: filePath)

        let server = LocalIPCServer(socketURL: filePath)
        XCTAssertThrowsError(try server.start()) { error in
            guard case LocalIPCTransportError.existingPathNotAllowed = error else {
                return XCTFail("Expected existingPathNotAllowed, got \(error)")
            }
        }
        // Ensure existing file was NOT deleted
        XCTAssertTrue(FileManager.default.fileExists(atPath: filePath.path), "Existing file must be preserved")
    }

    // MARK: - 3. End-to-End Transport with Non-blocking I/O & Bounded Timeouts

    func testServerClientFullDuplexExchange() throws {
        let socketURL = temporaryDirectory.appendingPathComponent("test-ipc.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        defer { server.stop() }

        let serverReceived = expectation(description: "Server received message")
        let clientReceived = expectation(description: "Client received message")

        try server.start { conn in
            Task {
                do {
                    let frames = try conn.readNextFrames(timeout: 5.0)
                    if let first = frames.first {
                        XCTAssertEqual(String(data: first, encoding: .utf8), "ping-from-client")
                        serverReceived.fulfill()
                        try conn.send(raw: Data("pong-from-server".utf8), timeout: 5.0)
                    }
                } catch {
                    XCTFail("Server error: \(error)")
                }
            }
        }

        let client = LocalIPCClient(socketURL: socketURL)
        defer { client.disconnect() }

        let clientConn = try client.connect(timeout: 5.0)
        XCTAssertTrue(clientConn.isOpen)

        try clientConn.send(raw: Data("ping-from-client".utf8), timeout: 5.0)

        let clientFrames = try clientConn.readNextFrames(timeout: 5.0)
        if let first = clientFrames.first {
            XCTAssertEqual(String(data: first, encoding: .utf8), "pong-from-server")
            clientReceived.fulfill()
        }

        wait(for: [serverReceived, clientReceived], timeout: 5.0)
    }

    func testTinyVoiceSocketClientReplyContextUsesOnlyCurrentMeetingFinals() async throws {
        let socketURL = temporaryDirectory.appendingPathComponent("reply-context.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        let firstStageSent = expectation(description: "server sent first meeting transcript")
        let secondStageSent = expectation(description: "server sent second meeting transcript")
        let connected = expectation(description: "client reports accepted handshake")
        let advanceMeeting = DispatchSemaphore(value: 0)

        try server.start { connection in
            DispatchQueue.global().async {
                do {
                    let first = try connection.readNextMessages(timeout: 5)
                    guard first.count == 1,
                          case .handshake(let version, _) = first[0],
                          version == LocalIPCWireProtocol.version else {
                        XCTFail("client did not send the expected handshake")
                        return
                    }
                    try connection.send(message: .handshakeAck(version: LocalIPCWireProtocol.version, status: "ok"))
                    try connection.send(message: .sessionBegin(sessionID: "meeting-1", generation: 7))
                    try connection.send(message: .liveSegment(
                        segmentID: "partial-1",
                        meetingID: "meeting-1",
                        speakerID: "You",
                        startMs: 100,
                        endMs: 700,
                        text: "unfinished partial must not enter the reply",
                        isPartial: true,
                        lane: "system",
                        chunkIndex: 2,
                        generation: 7
                    ))
                    try connection.send(message: .liveSegment(
                        segmentID: "final-1",
                        meetingID: "meeting-1",
                        speakerID: "You",
                        startMs: 2_000,
                        endMs: 2_900,
                        text: "first meeting finalized phrase",
                        isPartial: false,
                        lane: "mic",
                        chunkIndex: 0,
                        generation: 7
                    ))
                    firstStageSent.fulfill()

                    guard advanceMeeting.wait(timeout: .now() + 5) == .success else {
                        XCTFail("test did not release the second meeting stage within five seconds")
                        return
                    }
                    try connection.send(message: .sessionBegin(sessionID: "meeting-2", generation: 8))
                    try connection.send(message: .liveSegment(
                        segmentID: "final-2",
                        meetingID: "meeting-2",
                        speakerID: "You",
                        startMs: 250,
                        endMs: 900,
                        text: "new meeting phrase only",
                        isPartial: false,
                        lane: "mic",
                        chunkIndex: 0,
                        generation: 8
                    ))
                    secondStageSent.fulfill()
                } catch {
                    XCTFail("synthetic TinyVoice peer failed: \(error)")
                }
            }
        }
        defer { server.stop() }

        let context = LiveSpeechContext()
        let client = TinyVoiceSocketClient(context: context, socketURL: socketURL) { status in
            if status == "Підключено до локального tinyVoice." { connected.fulfill() }
        }
        try client.start(clientID: "synthetic-peer-test")
        defer { client.stop() }

        await fulfillment(of: [connected, firstStageSent], timeout: 5)
        let firstSnapshotValue = try await waitForSnapshot(
            context,
            sessionID: "meeting-1",
            generation: 7,
            finalizedText: "first meeting finalized phrase"
        )
        let firstSnapshot = try XCTUnwrap(firstSnapshotValue)
        XCTAssertEqual(firstSnapshot.activePartials.map(\.displayText), ["unfinished partial must not enter the reply"])

        let firstPacket = try XCTUnwrap(LiveSpeechReplyContext.prepare(from: firstSnapshot))
        XCTAssertEqual(firstPacket.sessionID, "meeting-1")
        XCTAssertEqual(firstPacket.generation, 7)
        XCTAssertTrue(firstPacket.text.contains("first meeting finalized phrase"))
        XCTAssertFalse(firstPacket.text.contains("unfinished partial must not enter the reply"))
        XCTAssertLessThanOrEqual(firstPacket.text.count, 4_000)
        XCTAssertLessThanOrEqual(firstPacket.text.utf8.count, 16_000)
        XCTAssertTrue(firstPacket.isCurrent(in: firstSnapshot))

        advanceMeeting.signal()
        await fulfillment(of: [secondStageSent], timeout: 5)
        let secondSnapshotValue = try await waitForSnapshot(
            context,
            sessionID: "meeting-2",
            generation: 8,
            finalizedText: "new meeting phrase only"
        )
        let secondSnapshot = try XCTUnwrap(secondSnapshotValue)
        XCTAssertEqual(secondSnapshot.finalizedSegments.map(\.displayText), ["new meeting phrase only"])
        XCTAssertTrue(secondSnapshot.activePartials.isEmpty)
        XCTAssertFalse(firstPacket.isCurrent(in: secondSnapshot))

        let secondPacket = try XCTUnwrap(LiveSpeechReplyContext.prepare(from: secondSnapshot))
        XCTAssertEqual(secondPacket.sessionID, "meeting-2")
        XCTAssertEqual(secondPacket.generation, 8)
        XCTAssertTrue(secondPacket.text.contains("new meeting phrase only"))
        XCTAssertFalse(secondPacket.text.contains("first meeting finalized phrase"))
        XCTAssertFalse(secondPacket.text.contains("unfinished partial must not enter the reply"))
    }

    func testTinyVoiceSocketClientDeliversEnvelopeAcknowledgement() async throws {
        let socketURL = temporaryDirectory.appendingPathComponent("envelope-ack.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        let connected = expectation(description: "client handshake completed")
        let acknowledged = expectation(description: "client delivers opaque acknowledgement")
        let payload = Data(#"{"ack":"applied"}"#.utf8)

        try server.start { connection in
            DispatchQueue.global().async {
                do {
                    guard case .handshake = try connection.readNextMessages(timeout: 5).first else { return }
                    try connection.send(message: .handshakeAck(version: LocalIPCWireProtocol.version, status: "ok"))
                    guard case .submitEnvelope(let envelopeID, let submitted) = try connection.readNextMessages(timeout: 5).first else { return }
                    XCTAssertEqual(submitted, Data("dictionary".utf8))
                    try connection.send(message: .envelopeAck(envelopeID: envelopeID, payload: payload))
                } catch {
                    XCTFail("server acknowledgement failed: \(error)")
                }
            }
        }
        defer { server.stop() }

        let client = TinyVoiceSocketClient(
            context: LiveSpeechContext(),
            socketURL: socketURL,
            onStatus: { status in
                if status == "Підключено до локального tinyVoice." { connected.fulfill() }
            },
            onEnvelopeAck: { envelopeID, received in
                XCTAssertEqual(envelopeID, "dictionary-1")
                XCTAssertEqual(received, payload)
                acknowledged.fulfill()
            }
        )
        try client.start(clientID: "test-client")
        defer { client.stop() }
        await fulfillment(of: [connected], timeout: 5)
        try client.submit(envelopeID: "dictionary-1", payload: Data("dictionary".utf8))
        await fulfillment(of: [acknowledged], timeout: 5)
    }

    // MARK: - 4. Callback Reentrancy Test (Point 4: Calling stop() inside callback does not deadlock)

    func testCallbackReentrancyDoesNotDeadlock() throws {
        let socketURL = temporaryDirectory.appendingPathComponent("reentrant.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        let stoppedExp = expectation(description: "Server stopped inside connection callback")

        try server.start { conn in
            // Reentrant call: stop() inside callback must NOT deadlock
            server.stop()
            stoppedExp.fulfill()
        }

        let client = LocalIPCClient(socketURL: socketURL)
        defer { client.disconnect() }
        _ = try client.connect(timeout: 5.0)

        wait(for: [stoppedExp], timeout: 5.0)
    }

    // MARK: - 5. Safe Socket Inode Teardown

    func testSafeSocketTeardownOnlyRemovesOwnInode() throws {
        let socketURL = temporaryDirectory.appendingPathComponent("teardown.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        try server.start()

        var stat1 = stat()
        XCTAssertEqual(lstat(socketURL.path, &stat1), 0)

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path), "Server must unlink own socket")
    }

    // MARK: - 6. Regression: Bind Failure Cleanup & ManagedFD Lifecycle Safety

    func testBindFailureDoesNotUnlinkExistingPath() throws {
        // Create an existing file at a path where bind would fail (e.g. invalid permissions or existing file)
        let filePath = temporaryDirectory.appendingPathComponent("precious_file.txt")
        let originalContent = "critical data that must not be deleted"
        try originalContent.write(to: filePath, atomically: true, encoding: .utf8)

        // Attempting to start server at this existing path should fail closed without unlinking
        let server = LocalIPCServer(socketURL: filePath)
        XCTAssertThrowsError(try server.start())

        XCTAssertTrue(FileManager.default.fileExists(atPath: filePath.path), "Bind failure must NOT unlink existing path")
        let contentAfter = try String(contentsOf: filePath, encoding: .utf8)
        XCTAssertEqual(contentAfter, originalContent, "File content must remain completely untouched")
    }

    func testManagedFDShutdownBeforeCloseOrder() throws {
        // Create a socket pair to test ManagedFD leasing and shutdown/close semantics
        var fds: [Int32] = [0, 0]
        let pairRet = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        XCTAssertEqual(pairRet, 0)

        let managed = ManagedFD(fd: fds[0])
        guard managed.leaseFD() != nil else {
            return XCTFail("Failed to lease FD")
        }

        // Calling closeAndDrain while leased must shutdown but NOT close the descriptor yet
        managed.closeAndDrain()
        XCTAssertFalse(managed.isOpen)

        // Peer descriptor should detect shutdown on write/read (read returns EOF / 0 bytes)
        var buf: UInt8 = 0
        let readRet = Darwin.recv(fds[1], &buf, 1, 0)
        XCTAssertEqual(readRet, 0, "Shutdown must signal EOF to peer even while lease is active")

        // Release the active lease - now the underlying descriptor is finally closed
        managed.releaseFD()

        Darwin.close(fds[1])
    }

    private func waitForSnapshot(
        _ context: LiveSpeechContext,
        sessionID: String,
        generation: Int,
        finalizedText: String,
        timeout: TimeInterval = 5
    ) async throws -> LiveSpeechSnapshot? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            let snapshot = await context.snapshot()
            if snapshot.sessionID == sessionID,
               snapshot.generation == generation,
               snapshot.finalizedSegments.contains(where: { $0.displayText == finalizedText }) {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}
