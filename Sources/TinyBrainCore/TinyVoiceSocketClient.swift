import Foundation

/// Default-off tinyVoice IPC client. It owns only an in-memory live context
/// and opaque request/ack bytes; it never opens tinyVoice's database.
public final class TinyVoiceSocketClient: @unchecked Sendable {
    private let client: LocalIPCClient
    private let context: LiveSpeechContext
    private let heartbeatInterval: TimeInterval
    private let onStatus: @Sendable (String) -> Void
    private let onEnvelopeAck: @Sendable (String, Data) -> Void
    private let lock = NSLock()
    private var connection: LocalIPCConnection?
    private var isReady = false
    private var reader: Task<Void, Never>?

    public init(
        context: LiveSpeechContext,
        socketURL: URL = LocalIPCTransportLimits.defaultSocketURL,
        heartbeatInterval: TimeInterval = 10,
        onStatus: @escaping @Sendable (String) -> Void = { _ in },
        onEnvelopeAck: @escaping @Sendable (String, Data) -> Void = { _, _ in }
    ) {
        self.context = context
        self.heartbeatInterval = min(10, LocalIPCTransportLimits.clampTimeout(heartbeatInterval))
        self.onStatus = onStatus
        self.onEnvelopeAck = onEnvelopeAck
        client = LocalIPCClient(socketURL: socketURL)
    }

    deinit { stop() }

    public func start(clientID: String = "tinyBrain") throws {
        lock.lock()
        defer { lock.unlock() }
        if connection != nil { return }
        let opened = try client.connect(timeout: 5)
        do {
            try opened.send(message: .handshake(version: LocalIPCWireProtocol.version, clientID: clientID))
        } catch {
            opened.close()
            client.disconnect()
            throw error
        }
        connection = opened
        isReady = false
        let handshakeDeadline = LocalIPCTransportLimits.monotonicNow() + 5
        reader = Task.detached(priority: .utility) { [weak self, weak opened] in
            guard let self, let opened else { return }
            var lastHeartbeat = LocalIPCTransportLimits.monotonicNow()
            do {
                while !Task.isCancelled, self.owns(opened), opened.isOpen {
                    let ready = self.ready(on: opened)
                    let remainingHandshake = handshakeDeadline - LocalIPCTransportLimits.monotonicNow()
                    if !ready && remainingHandshake <= 0 { throw LocalIPCTransportError.timedOut }
                    let untilHeartbeat = self.heartbeatInterval
                        - (LocalIPCTransportLimits.monotonicNow() - lastHeartbeat)
                    let messages = try opened.readNextMessages(
                        timeout: ready ? untilHeartbeat : remainingHandshake,
                        allowIdleTimeout: ready
                    )
                    for message in messages {
                        try Task.checkCancellation()
                        if !self.ready(on: opened), LocalIPCTransportLimits.monotonicNow() >= handshakeDeadline {
                            throw LocalIPCTransportError.timedOut
                        }
                        try await self.consume(message, on: opened)
                    }
                    if self.ready(on: opened),
                       LocalIPCTransportLimits.monotonicNow() - lastHeartbeat >= self.heartbeatInterval {
                        try opened.send(message: .ping(nonce: UUID().uuidString))
                        lastHeartbeat = LocalIPCTransportLimits.monotonicNow()
                    }
                }
            } catch {
                await self.context.stopIPC(ifCurrent: { self.owns(opened) })
                if self.finishReading(opened), !Task.isCancelled {
                    self.onStatus("Локальний міст роз’єднано: \(error.localizedDescription)")
                }
            }
        }
    }

    public func stop() {
        lock.lock()
        let opened = connection
        connection = nil
        isReady = false
        let task = reader
        reader = nil
        task?.cancel()
        opened?.close()
        client.disconnect()
        lock.unlock()
    }

    public func submit(envelopeID: String, payload: Data) throws {
        lock.lock()
        let opened = connection
        let ready = isReady
        lock.unlock()
        guard let opened, ready else { throw LocalIPCTransportError.connectionClosed }
        try opened.send(message: .submitEnvelope(envelopeID: envelopeID, payload: payload))
    }

    private func consume(_ message: LocalIPCWireMessage, on opened: LocalIPCConnection) async throws {
        guard owns(opened) else { return }
        switch message {
        case .handshakeAck(let version, let status):
            guard version == LocalIPCWireProtocol.version, status == "ok" else {
                throw LocalIPCTransportError.malformedFrame("Локальний міст відхилив підключення.")
            }
            if markReady(on: opened) { onStatus("Підключено до локального tinyVoice.") }
        case .ping, .pong:
            break // Legacy owner bridge need not implement pong to keep its inbound read alive.
        case .envelopeAck(let envelopeID, let payload):
            guard ready(on: opened) else { throw LocalIPCTransportError.malformedFrame("Acknowledgement before handshake") }
            onEnvelopeAck(envelopeID, payload)
        default:
            guard ready(on: opened) else { throw LocalIPCTransportError.malformedFrame("Application event before handshake") }
            await context.consumeIPC(message, ifCurrent: { self.ready(on: opened) })
        }
    }

    private func markReady(on opened: LocalIPCConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard connection === opened else { return false }
        isReady = true
        return true
    }

    private func owns(_ opened: LocalIPCConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection === opened
    }

    private func ready(on opened: LocalIPCConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection === opened && isReady
    }

    private func finishReading(_ opened: LocalIPCConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard connection === opened else { return false }
        connection = nil
        isReady = false
        reader = nil
        opened.close()
        client.disconnect()
        return true
    }
}

extension LiveSpeechContext {
    /// Ownership is evaluated on the actor, atomically with the live mutation.
    func consumeIPC(_ message: LocalIPCWireMessage, ifCurrent: @Sendable () -> Bool) {
        guard ifCurrent() else { return }
        switch message {
        case .sessionBegin(let sessionID, let generation):
            beginSession(sessionID: sessionID, generation: generation)
        case .liveSegment(let id, let meeting, let speaker, let start, let end, let text, let partial, let lane, let chunk, let generation):
            _ = receiveSegment(LiveSpeechSegment(
                segmentID: id, meetingID: meeting, speakerID: speaker, startMs: start, endMs: end,
                text: text, isPartial: partial, lane: lane, chunkIndex: chunk,
                generation: generation, revision: generation
            ))
        case .retractSegment(let id, let generation):
            guard snapshot().generation == generation else { return }
            _ = retractPartial(segmentID: id)
        case .sessionStop(let generation):
            guard snapshot().generation == generation else { return }
            stop()
        default: break
        }
    }

    func stopIPC(ifCurrent: @Sendable () -> Bool) {
        guard ifCurrent() else { return }
        stop()
    }
}
