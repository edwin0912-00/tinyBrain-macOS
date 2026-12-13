import Foundation
import TinyBrainCore

@main
struct IPCProbe {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            printUsage()
            exit(1)
        }

        let mode = args[1]
        guard let socketPath = parseSocketPath(from: args) else {
            print("[IPCProbe Error] A dedicated private socket path must be explicitly provided via --socket <path> inside a secure 0700 directory.")
            exit(1)
        }

        switch mode {
        case "--server":
            await runServer(socketPath: socketPath)
        case "--client":
            await runClient(socketPath: socketPath)
        default:
            printUsage()
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        Usage: swift Tools/IPCProbe.swift [--server | --client] --socket <path>

        Modes:
          --server   Runs as tinyVoice IPC server, accepts connections, sends ASR segments, acks envelopes.
          --client   Runs as tinyBrain IPC client, connects to server, receives ASR segments, sends transaction envelope.

        Options:
          --socket   Required. Explicit path to AF_UNIX socket inside a secure 0700 directory owned by current user.
        """)
    }

    private static func parseSocketPath(from args: [String]) -> String? {
        if let idx = args.firstIndex(of: "--socket"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }

    // MARK: - Server Mode (Simulating tinyVoice)

    private static func runServer(socketPath: String) async {
        let socketURL = URL(fileURLWithPath: socketPath)
        print("[IPCProbe Server] Starting server on \(socketURL.path)...")

        let server = LocalIPCServer(socketURL: socketURL)
        let serverDone = AsyncSignal()

        do {
            try server.start { conn in
                print("[IPCProbe Server] Client connected. Performing strict handshake & sequence validation...")
                Task {
                    do {
                        // 1. Read handshake
                        let msgs = try conn.readNextMessages(timeout: 5.0)
                        guard let first = msgs.first, case .handshake(let ver, let clientID) = first else {
                            print("[IPCProbe Server] Protocol error: Expected handshake, got: \(msgs)")
                            conn.close()
                            await serverDone.signal()
                            return
                        }

                        // Version negotiation (Point 8)
                        guard ver == 1 else {
                            print("[IPCProbe Server] Rejected unsupported client version: \(ver)")
                            try conn.send(message: .handshakeAck(version: 1, status: "rejected_unsupported_version"))
                            conn.close()
                            await serverDone.signal()
                            return
                        }

                        print("[IPCProbe Server] Handshake verified: client=\(clientID), version=\(ver)")
                        try conn.send(message: .handshakeAck(version: 1, status: "ok"))

                        // 2. Stream live ASR segments
                        print("[IPCProbe Server] Disagreeing with stale sessions: Sending sessionBegin(gen=1)...")
                        try conn.send(message: .sessionBegin(sessionID: "probe-meeting-1", generation: 1))

                        print("[IPCProbe Server] Streaming live partial ASR liveSegment...")
                        try conn.send(message: .liveSegment(
                            segmentID: "seg-probe-1",
                            meetingID: "probe-meeting-1",
                            speakerID: "speaker-0",
                            startMs: 0,
                            endMs: 3000,
                            text: "Testing native AF_UNIX transport",
                            isPartial: true,
                            lane: "mic",
                            chunkIndex: 0,
                            generation: 1
                        ))

                        // 3. Send retraction
                        print("[IPCProbe Server] Emitting echo retraction for seg-probe-1...")
                        try conn.send(message: .retractSegment(segmentID: "seg-probe-1", generation: 1))

                        // 4. Send finalized segment
                        print("[IPCProbe Server] Emitting finalized ASR liveSegment...")
                        try conn.send(message: .liveSegment(
                            segmentID: "seg-probe-2",
                            meetingID: "probe-meeting-1",
                            speakerID: "speaker-0",
                            startMs: 0,
                            endMs: 3000,
                            text: "Testing native AF_UNIX transport verified",
                            isPartial: false,
                            lane: "mic",
                            chunkIndex: 0,
                            generation: 1
                        ))

                        // 5. Wait for knowledge envelope submission
                        print("[IPCProbe Server] Awaiting knowledge envelope submission from client...")
                        let incoming = try conn.readNextMessages(timeout: 5.0)
                        var envelopeFound = false
                        for msg in incoming {
                            if case .submitEnvelope(let envelopeID, let payload) = msg {
                                let decoder = JSONDecoder()
                                decoder.dateDecodingStrategy = .iso8601
                                let env = try decoder.decode(KnowledgeExchangeEnvelope.self, from: payload)
                                envelopeFound = true
                                print("[IPCProbe Server] Received envelope: \(env.envelopeID) with \(env.transactions.count) transactions")
                                var acks: [KnowledgeExchangeAck] = []
                                for tx in env.transactions {
                                    acks.append(KnowledgeExchangeAck(
                                        transactionID: tx.id,
                                        idempotencyKey: tx.idempotencyKey,
                                        status: .applied,
                                        appliedRevision: 1,
                                        affectedRecordIDs: ["c-probe-1"],
                                        detail: "Transport roundtrip echo (proves transport only, not knowledge commit)"
                                    ))
                                }
                                let encoder = JSONEncoder()
                                encoder.dateEncodingStrategy = .iso8601
                                try conn.send(message: .envelopeAck(envelopeID: envelopeID, payload: try encoder.encode(acks)))
                                print("[IPCProbe Server] Dispatched envelopeAck successfully.")
                            }
                        }

                        guard envelopeFound else {
                            print("[IPCProbe Server] Sequence error: Expected submitEnvelope but was not found in: \(incoming)")
                            conn.close()
                            await serverDone.signal()
                            return
                        }

                        // 6. Stop session
                        try conn.send(message: .sessionStop(generation: 1))
                        print("[IPCProbe Server] Session completed. Closing connection.")
                        conn.close()
                        await serverDone.signal()
                    } catch {
                        print("[IPCProbe Server] Error in client handler: \(error)")
                        conn.close()
                        await serverDone.signal()
                    }
                }
            }

            print("[IPCProbe Server] Listening with 10.0s timeout...")
            await serverDone.wait(timeoutSeconds: 10.0)
            server.stop()
            print("[IPCProbe Server] Clean shutdown complete.")
        } catch {
            print("[IPCProbe Server] Fatal server error: \(error)")
            exit(1)
        }
    }

    // MARK: - Client Mode (Simulating tinyBrain)

    private static func runClient(socketPath: String) async {
        let socketURL = URL(fileURLWithPath: socketPath)
        print("[IPCProbe Client] Connecting to \(socketURL.path)...")

        let client = LocalIPCClient(socketURL: socketURL)
        do {
            let conn = try client.connect(timeout: 5.0)
            print("[IPCProbe Client] Connected! Initiating handshake...")

            try conn.send(message: .handshake(version: 1, clientID: "tinyBrain-ProbeClient"))

            var sessionActive = true
            var sawHandshakeAck = false
            var sawPartial = false
            var sawRetraction = false
            var sawFinalized = false
            var sawAck = false

            while sessionActive && conn.isOpen {
                let msgs = try conn.readNextMessages(timeout: 5.0)
                for msg in msgs {
                    switch msg {
                    case .handshakeAck(let ver, let status):
                        print("[IPCProbe Client] HandshakeAck: version=\(ver), status=\(status)")
                        guard ver == 1, status == "ok" else {
                            print("[IPCProbe Client] Handshake rejected by server!")
                            sessionActive = false
                            break
                        }
                        sawHandshakeAck = true
                    case .sessionBegin(let sID, let gen):
                        print("[IPCProbe Client] sessionBegin: id=\(sID), gen=\(gen)")
                    case .liveSegment(let segID, _, _, _, _, let text, let isPartial, _, _, let gen):
                        print("[IPCProbe Client] liveSegment: id=\(segID), text='\(text)', partial=\(isPartial), gen=\(gen)")
                        if isPartial { sawPartial = true } else { sawFinalized = true }
                    case .retractSegment(let segID, let gen):
                        print("[IPCProbe Client] retractSegment: id=\(segID), gen=\(gen)")
                        sawRetraction = true
                    case .sessionStop(let gen):
                        print("[IPCProbe Client] sessionStop: gen=\(gen). Ending receive loop.")
                        sessionActive = false
                    case .envelopeAck(let envID, let payload):
                        let decoder = JSONDecoder()
                        decoder.dateDecodingStrategy = .iso8601
                        let acks = try decoder.decode([KnowledgeExchangeAck].self, from: payload)
                        print("[IPCProbe Client] envelopeAck: envelopeID=\(envID), acksCount=\(acks.count), firstStatus=\(acks.first?.status.rawValue ?? "nil")")
                        sawAck = true
                    default:
                        print("[IPCProbe Client] Received message: \(msg)")
                    }
                }

                // Send test envelope once live speech is detected
                if sawPartial && !sawAck && sessionActive {
                    print("[IPCProbe Client] Submitting test knowledge envelope...")
                    let envelope = KnowledgeExchangeEnvelope(
                        originApp: "tinyBrain",
                        transactions: [
                            KnowledgeExchangeTransaction(
                                idempotencyKey: "probe-tx-1",
                                mutation: .proposeClaim(ProposeClaimPayload(
                                    claimID: "c-probe-1",
                                    text: "AF_UNIX socket transport operational",
                                    segmentIDs: ["seg-probe-2"]
                                ))
                            )
                        ]
                    )
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    try conn.send(message: .submitEnvelope(envelopeID: envelope.envelopeID, payload: try encoder.encode(envelope)))
                }
            }

            client.disconnect()
            print("[IPCProbe Client] Clean disconnect complete.")

            // Assert contract completion
            guard sawHandshakeAck && sawPartial && sawRetraction && sawFinalized && sawAck else {
                print("[IPCProbe Client] Contract verification failed: not all expected phases occurred!")
                exit(1)
            }
            print("[IPCProbe Client] All IPC sequence assertions passed successfully.")
        } catch {
            print("[IPCProbe Client] Fatal client error: \(error)")
            exit(1)
        }
    }
}

// MARK: - Asynchronous Signal Helper (Point 9)

private actor AsyncSignal {
    private var isSignaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !isSignaled else { return }
        isSignaled = true
        for cont in continuations {
            cont.resume()
        }
        continuations.removeAll()
    }

    func wait(timeoutSeconds: TimeInterval) async {
        if isSignaled { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    Task {
                        await self.addContinuation(cont)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
        }
    }

    private func addContinuation(_ cont: CheckedContinuation<Void, Never>) {
        if isSignaled {
            cont.resume()
        } else {
            continuations.append(cont)
        }
    }
}
