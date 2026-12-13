import Darwin
import Foundation
import XCTest
@testable import TinyBrainCore

final class IPCLivenessTests: XCTestCase {
    func testIdlePollingPreservesStrictAndPartialFrameDeadlines() throws {
        var descriptors: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
        let connection = LocalIPCConnection(fd: descriptors[0])
        defer { connection.close(); Darwin.close(descriptors[1]) }
        try LocalIPCSecurity.setNonBlocking(on: descriptors[0])
        XCTAssertThrowsError(try connection.readNextFrames(timeout: 0.05)) {
            XCTAssertEqual($0 as? LocalIPCTransportError, .timedOut)
        }
        XCTAssertEqual(try connection.readNextFrames(timeout: 0.05, allowIdleTimeout: true), [])
        let fragment = Data("{\"type\":\"ping\"".utf8)
        _ = fragment.withUnsafeBytes { Darwin.send(descriptors[1], $0.baseAddress, $0.count, 0) }
        XCTAssertThrowsError(try connection.readNextFrames(timeout: 0.05, allowIdleTimeout: true)) {
            XCTAssertEqual($0 as? LocalIPCTransportError, .timedOut)
        }
    }

    func testHeartbeatsContinueDuringSilenceAndIncomingTraffic() async throws {
        try await heartbeatExchange(interval: 0.05, sendTraffic: false)
        try await heartbeatExchange(interval: 0.05, sendTraffic: true)
    }

    func testProductionDefaultHeartbeatSurvivesThirtySecondSilence() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_IPC_SOAK"] == "1" else {
            throw XCTSkip("Production interval soak is explicitly run separately.")
        }
        try await heartbeatExchange(interval: nil, sendTraffic: false)
    }

    func testHandshakeDeadlineIsNotRenewedByNonAckTraffic() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = LocalIPCServer(socketURL: directory.appendingPathComponent("ipc.sock"))
        defer { server.stop() }
        try server.start { connection in
            DispatchQueue.global().async {
                do {
                    _ = try connection.readNextMessages(timeout: 1)
                    for index in 0..<60 {
                        guard connection.isOpen else { return }
                        try connection.send(message: .ping(nonce: "pre-ack-\(index)"))
                        let premature = try connection.readNextMessages(timeout: 0.05, allowIdleTimeout: true)
                        XCTAssertTrue(premature.isEmpty, "Client must send no heartbeat before the accepted handshake")
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                } catch { /* Expected when the absolute handshake deadline closes the peer. */ }
            }
        }
        let disconnected = expectation(description: "unacknowledged peer reaches absolute deadline")
        let context = LiveSpeechContext()
        let started = LocalIPCTransportLimits.monotonicNow()
        let client = TinyVoiceSocketClient(context: context, socketURL: server.socketURL) { status in
            if status.contains("роз’єднано") { disconnected.fulfill() }
        }
        defer { client.stop() }
        try client.start()
        await fulfillment(of: [disconnected], timeout: 6)
        XCTAssertLessThan(LocalIPCTransportLimits.monotonicNow() - started, 6)
        let snapshot = await context.snapshot()
        XCTAssertNil(snapshot.sessionID)
        XCTAssertThrowsError(try client.submit(envelopeID: "not-ready", payload: Data()))
    }

    func testStaleConnectionCannotMutateNewMeetingAtActorBoundary() async {
        let context = LiveSpeechContext()
        await context.consumeIPC(.sessionBegin(sessionID: "new", generation: 8), ifCurrent: { true })
        await context.consumeIPC(.liveSegment(
            segmentID: "new", meetingID: "new", speakerID: "You", startMs: 0, endMs: 1,
            text: "Current partial", isPartial: true, lane: "mic", chunkIndex: 0, generation: 8
        ), ifCurrent: { true })
        let staleMessages: [LocalIPCWireMessage] = [
            .sessionBegin(sessionID: "old", generation: 2),
            .liveSegment(segmentID: "old", meetingID: "new", speakerID: "You", startMs: 0,
                         endMs: 1, text: "old connection", isPartial: false, lane: "mic", chunkIndex: 0, generation: 8),
            .retractSegment(segmentID: "new", generation: 8), .sessionStop(generation: 8)
        ]
        for message in staleMessages { await context.consumeIPC(message, ifCurrent: { false }) }
        await context.stopIPC(ifCurrent: { false })
        let snapshot = await context.snapshot()
        XCTAssertEqual(snapshot.sessionID, "new")
        XCTAssertEqual(snapshot.generation, 8)
        XCTAssertEqual(snapshot.state, .streaming)
        XCTAssertTrue(snapshot.finalizedSegments.isEmpty)
        XCTAssertEqual(snapshot.activePartials.map(\.text), ["Current partial"])
    }

    func testEOFAllowsExplicitReconnectWithoutRetainingReadyState() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketURL = directory.appendingPathComponent("ipc.sock")
        let server = LocalIPCServer(socketURL: socketURL)
        defer { server.stop() }
        let disconnected = expectation(description: "EOF disconnects first peer")
        try server.start { connection in
            DispatchQueue.global().async {
                do {
                    _ = try connection.readNextMessages(timeout: 1)
                    try connection.send(message: .handshakeAck(version: 1, status: "ok"))
                    connection.close()
                } catch { XCTFail("first peer: \(error)") }
            }
        }
        let context = LiveSpeechContext()
        let client = TinyVoiceSocketClient(context: context, socketURL: socketURL) { status in
            if status.contains("роз’єднано") { disconnected.fulfill() }
        }
        defer { client.stop() }
        try client.start()
        await fulfillment(of: [disconnected], timeout: 2)
        XCTAssertThrowsError(try client.submit(envelopeID: "closed", payload: Data()))
        server.stop()
        try server.start { connection in
            DispatchQueue.global().async {
                do {
                    _ = try connection.readNextMessages(timeout: 1)
                    try connection.send(message: .handshakeAck(version: 1, status: "ok"))
                    try connection.send(message: .sessionBegin(sessionID: "reconnected", generation: 9))
                } catch { XCTFail("second peer: \(error)") }
            }
        }
        try client.start()
        for _ in 0..<100 {
            if await context.snapshot().sessionID == "reconnected" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = await context.snapshot()
        XCTAssertEqual(snapshot.sessionID, "reconnected")
        XCTAssertEqual(snapshot.state, .streaming)
    }

    private func heartbeatExchange(interval: TimeInterval?, sendTraffic: Bool) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = LocalIPCServer(socketURL: directory.appendingPathComponent("ipc.sock"))
        defer { server.stop() }
        let completed = expectation(description: "four heartbeats then a final segment")
        let started = LocalIPCTransportLimits.monotonicNow()
        try server.start { connection in
            DispatchQueue.global().async {
                var timer: DispatchSourceTimer?
                if sendTraffic {
                    let source = DispatchSource.makeTimerSource(queue: .global())
                    source.schedule(deadline: .now(), repeating: .milliseconds(10))
                    source.setEventHandler { try? connection.send(message: .pong(nonce: "incoming-traffic")) }
                    source.resume()
                    timer = source
                }
                defer { timer?.cancel() }
                do {
                    _ = try connection.readNextMessages(timeout: 1)
                    try connection.send(message: .handshakeAck(version: 1, status: "ok"))
                    try connection.send(message: .sessionBegin(sessionID: "after-silence", generation: 5))
                    var count = 0
                    while count < 4 {
                        for message in try connection.readNextMessages(timeout: interval == nil ? 30 : 1) {
                            if case .ping = message { count += 1 }
                        }
                    }
                    try connection.send(message: .liveSegment(
                        segmentID: "late-final", meetingID: "after-silence", speakerID: "You",
                        startMs: 0, endMs: 100, text: "Final after silence", isPartial: false,
                        lane: "mic", chunkIndex: 0, generation: 5
                    ))
                    completed.fulfill()
                } catch { XCTFail("heartbeat peer: \(error)") }
            }
        }
        let context = LiveSpeechContext()
        let client: TinyVoiceSocketClient
        if let interval {
            client = TinyVoiceSocketClient(context: context, socketURL: server.socketURL, heartbeatInterval: interval)
        } else {
            client = TinyVoiceSocketClient(context: context, socketURL: server.socketURL)
        }
        defer { client.stop() }
        try client.start()
        await fulfillment(of: [completed], timeout: interval == nil ? 45 : 3)
        for _ in 0..<100 {
            if await context.snapshot().finalizedSegments.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = await context.snapshot()
        XCTAssertEqual(snapshot.state, .streaming)
        XCTAssertEqual(snapshot.finalizedSegments.map(\.text), ["Final after silence"])
        let elapsed = LocalIPCTransportLimits.monotonicNow() - started
        if interval == nil { XCTAssertGreaterThan(elapsed, 30) }
        print("SYNTHETIC_IPC_HEARTBEAT elapsed_s=\(elapsed) production_default=\(interval == nil) incoming_traffic=\(sendTraffic)")
    }

    private func temporaryDirectory() throws -> URL {
        let url = URL(fileURLWithPath: "/private/tmp/tinybrain-liveness-\(UUID().uuidString)", isDirectory: true)
        try LocalIPCSecurity.prepareOrValidateDirectory(at: url)
        return url
    }
}
