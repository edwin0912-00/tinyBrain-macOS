import Foundation

// MARK: - Live Speech Segment

/// A transcript segment received from tinyVoice's live streaming ASR or finalized pass.
///
/// Unlike finalized records in `transcripts.jsonl` / `segments.jsonl`, live segments carry
/// `isPartial == true` during speech, can be superseded by newer partials, retracted
/// (e.g. echo cancellation or speech rejection), or discarded on generation invalidation.
public struct LiveSpeechSegment: Identifiable, Codable, Equatable, Sendable {
    public var id: String { segmentID }

    public let segmentID: String
    public let meetingID: String
    public let speakerID: String
    public let profileID: String?
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let textEdited: String?
    public let language: String?
    public let isPartial: Bool
    public let lane: String // "mic" or "system"
    public let chunkIndex: Int
    public let generation: Int
    public let revision: Int
    public let sourceProvenance: String?
    public let receivedAt: Date

    public init(
        segmentID: String,
        meetingID: String,
        speakerID: String,
        profileID: String? = nil,
        startMs: Int,
        endMs: Int,
        text: String,
        textEdited: String? = nil,
        language: String? = nil,
        isPartial: Bool,
        lane: String = "mic",
        chunkIndex: Int = 0,
        generation: Int = 0,
        revision: Int = 0,
        sourceProvenance: String? = "tinyVoice.liveStreaming",
        receivedAt: Date = Date()
    ) {
        self.segmentID = segmentID
        self.meetingID = meetingID
        self.speakerID = speakerID
        self.profileID = profileID
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
        self.textEdited = textEdited
        self.language = language
        self.isPartial = isPartial
        self.lane = lane
        self.chunkIndex = chunkIndex
        self.generation = generation
        self.revision = revision
        self.sourceProvenance = sourceProvenance
        self.receivedAt = receivedAt
    }

    public var displayText: String {
        textEdited ?? text
    }
}

// MARK: - Session State

public enum LiveSpeechSessionState: String, Codable, Equatable, Sendable {
    case idle
    case streaming
    case paused
    case stopped
}

// MARK: - Live Speech Snapshot

/// An immutable point-in-time view of live speech context.
public struct LiveSpeechSnapshot: Equatable, Sendable {
    public let sessionID: String?
    public let generation: Int
    public let state: LiveSpeechSessionState
    public let finalizedSegments: [LiveSpeechSegment]
    public let activePartials: [LiveSpeechSegment]
    public let fullTranscript: String
    public let lastReceivedAt: Date?
    public let totalPartialsEmitted: Int
    public let totalPartialsRetracted: Int
    public let totalFinalizedSegments: Int
    public let isStreamingASRActive: Bool
    public let isReadingFinalizedOnly: Bool

    public init(
        sessionID: String?,
        generation: Int,
        state: LiveSpeechSessionState,
        finalizedSegments: [LiveSpeechSegment],
        activePartials: [LiveSpeechSegment],
        fullTranscript: String,
        lastReceivedAt: Date?,
        totalPartialsEmitted: Int,
        totalPartialsRetracted: Int,
        totalFinalizedSegments: Int,
        isStreamingASRActive: Bool,
        isReadingFinalizedOnly: Bool
    ) {
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
        self.finalizedSegments = finalizedSegments
        self.activePartials = activePartials
        self.fullTranscript = fullTranscript
        self.lastReceivedAt = lastReceivedAt
        self.totalPartialsEmitted = totalPartialsEmitted
        self.totalPartialsRetracted = totalPartialsRetracted
        self.totalFinalizedSegments = totalFinalizedSegments
        self.isStreamingASRActive = isStreamingASRActive
        self.isReadingFinalizedOnly = isReadingFinalizedOnly
    }
}

// MARK: - Live Speech Context Actor

/// In-memory bounded session context for live/partial transcripts from tinyVoice.
///
/// Implements requirements from ACCEPTANCE.md item 11:
/// - Receives live streaming partials via `LiveTranscript.setOnPartial` contract.
/// - Bounded session and generation tracking.
/// - In-flight partial retraction and cancellation.
/// - Partials are never persisted to disk (`MeetingStore`).
/// - Replaces partials atomically when finalized segments arrive.
/// - Differentiates real streaming ASR from batch reading of completed transcripts.
public actor LiveSpeechContext {

    // MARK: - Configuration Limits
    public static let maximumActivePartials: Int = 50
    public static let maximumFinalizedSegments: Int = 1_000
    public static let maximumTranscriptCharacters: Int = 200_000

    // MARK: - State
    private var state: LiveSpeechSessionState = .idle
    private var sessionID: String?
    private var generation: Int = 0
    private var sessionStartedAt: Date?
    private var lastReceivedAt: Date?

    /// Active in-flight partials keyed by segmentID.
    private var activePartials: [String: LiveSpeechSegment] = [:]
    /// Ordered finalized segments.
    private var finalizedSegments: [LiveSpeechSegment] = []

    /// Telemetry counters proving real streaming ASR activity.
    private var totalPartialsEmitted: Int = 0
    private var totalPartialsRetracted: Int = 0

    public init() {}

    // MARK: - Session Lifecycle

    /// Begins a live speech streaming session.
    public func beginSession(sessionID: String, generation: Int = 0, startedAt: Date = Date()) {
        self.sessionID = sessionID
        self.generation = generation
        self.sessionStartedAt = startedAt
        self.state = .streaming
        self.lastReceivedAt = nil
        self.activePartials.removeAll()
        self.finalizedSegments.removeAll()
        self.totalPartialsEmitted = 0
        self.totalPartialsRetracted = 0
    }

    /// Pauses the live streaming session.
    public func pauseSession(sessionID: String? = nil) {
        guard sessionID == nil || sessionID == self.sessionID else { return }
        guard self.state == .streaming else { return }
        self.state = .paused
    }

    /// Resumes a paused live streaming session.
    public func resumeSession(sessionID: String? = nil) {
        guard sessionID == nil || sessionID == self.sessionID else { return }
        guard self.state == .paused else { return }
        self.state = .streaming
    }

    /// Stops the live streaming session.
    /// Increments generation, discarding all in-flight partials and invalidating
    /// any late recognitions still in flight (matching `LiveTranscript.stop()`).
    public func stop(sessionID: String? = nil) {
        guard sessionID == nil || sessionID == self.sessionID else { return }
        self.generation += 1
        self.activePartials.removeAll()
        self.state = .stopped
    }

    /// Resets context to idle.
    public func reset() {
        self.generation += 1
        self.sessionID = nil
        self.sessionStartedAt = nil
        self.activePartials.removeAll()
        self.finalizedSegments.removeAll()
        self.state = .idle
    }

    /// Ingests a segment delivered by tinyVoice's live pipeline.
    ///
    /// If `isPartial == true`:
    /// - Drops the segment if its generation is older than `self.generation` (stale/late).
    /// - Drops the segment if session state is stopped or idle (session stop handling).
    /// - Drops stale revision if an existing partial for `segmentID` has a strictly higher revision.
    /// - Updates or inserts into `activePartials`.
    /// - Enforces bounded buffer (`maximumActivePartials`).
    ///
    /// If `isPartial == false`:
    /// - Drops the segment if its generation is older than `self.generation`.
    /// - Finalizes the segment.
    /// - Removes any matching partials from `activePartials`.
    /// - Appends to `finalizedSegments` and enforces bounds.
    @discardableResult
    public func receiveSegment(_ segment: LiveSpeechSegment) -> Bool {
        // 1. Generation guard: late partials or finalized arriving after stop() or generation bump are dropped
        guard segment.generation == self.generation else {
            return false
        }

        // 2. State guard: reject segments received after session was stopped or while idle
        guard state == .streaming || state == .paused else {
            return false
        }

        // 3. Session guard: an active session requires an exact, nonempty meeting ID.
        if let currentSession = self.sessionID {
            guard !segment.meetingID.isEmpty, segment.meetingID == currentSession else { return false }
        }

        lastReceivedAt = segment.receivedAt

        if segment.isPartial {
            // Revision monotonicity guard: reject stale revision updates for the same partial segmentID
            if let existing = activePartials[segment.segmentID], segment.revision < existing.revision {
                return false
            }

            // Streaming partial
            activePartials[segment.segmentID] = segment
            totalPartialsEmitted += 1

            // Bounded buffer eviction: drop oldest partial if capacity exceeded
            if activePartials.count > Self.maximumActivePartials {
                if let oldestKey = activePartials.values.min(by: { $0.startMs < $1.startMs })?.segmentID {
                    activePartials.removeValue(forKey: oldestKey)
                }
            }
            return true
        } else {
            // Finalized segment: atomically clear any active partial matching this segment
            // (either exact segmentID, or "partial-" prefixed segmentID)
            activePartials.removeValue(forKey: segment.segmentID)
            activePartials.removeValue(forKey: "partial-" + segment.segmentID)

            // Also clear any partial that overlaps in lane and time window
            let overlappingKeys = activePartials.filter {
                $0.value.lane == segment.lane &&
                $0.value.chunkIndex == segment.chunkIndex &&
                abs($0.value.startMs - segment.startMs) < 1_000
            }.map(\.key)
            for k in overlappingKeys {
                activePartials.removeValue(forKey: k)
            }

            finalizedSegments.append(segment)

            // Bounded retention for finalized segments
            if finalizedSegments.count > Self.maximumFinalizedSegments {
                let excess = finalizedSegments.count - Self.maximumFinalizedSegments
                finalizedSegments.removeFirst(excess)
            }
            return true
        }
    }

    // MARK: - Retraction & Cancellation

    /// Explicitly retracts an in-flight partial (e.g. echo cancellation or recognizer rollback).
    @discardableResult
    public func retractPartial(segmentID: String) -> Bool {
        guard activePartials.removeValue(forKey: segmentID) != nil else {
            return false
        }
        totalPartialsRetracted += 1
        return true
    }

    /// Retracts all active partials without affecting finalized segments.
    public func cancelPartials() {
        totalPartialsRetracted += activePartials.count
        activePartials.removeAll()
    }

    // MARK: - Snapshot & Transcript Assembly

    /// Produces a thread-safe snapshot of the current transcript state.
    public func snapshot() -> LiveSpeechSnapshot {
        let sortedPartials = activePartials.values.sorted {
            $0.startMs == $1.startMs ? $0.segmentID < $1.segmentID : $0.startMs < $1.startMs
        }
        let fullText = assembleTranscript(finalized: finalizedSegments, partials: sortedPartials)

        return LiveSpeechSnapshot(
            sessionID: sessionID,
            generation: generation,
            state: state,
            finalizedSegments: finalizedSegments,
            activePartials: sortedPartials,
            fullTranscript: fullText,
            lastReceivedAt: lastReceivedAt,
            totalPartialsEmitted: totalPartialsEmitted,
            totalPartialsRetracted: totalPartialsRetracted,
            totalFinalizedSegments: finalizedSegments.count,
            isStreamingASRActive: state == .streaming && !activePartials.isEmpty,
            isReadingFinalizedOnly: totalPartialsEmitted == 0 && !finalizedSegments.isEmpty
        )
    }

    /// Verifies the streaming ASR contract:
    /// Returns true only if genuine streaming ASR (with live partials and generation bounds) is active,
    /// explicitly failing if only batch finalized transcripts are read.
    public func assertStreamingASRContract(readingFinalizedOnly: Bool) -> Bool {
        if readingFinalizedOnly {
            // Explicit requirement: Reading finalized transcripts alone is NOT streaming ASR.
            return false
        }
        return state == .streaming && totalPartialsEmitted > 0
    }

    // MARK: - Private Helpers

    private func assembleTranscript(
        finalized: [LiveSpeechSegment],
        partials: [LiveSpeechSegment]
    ) -> String {
        var lines: [String] = []

        for seg in finalized {
            let clockTime = formatClock(seg.startMs)
            lines.append("[\(clockTime)] \(seg.speakerID): \(seg.displayText)")
        }

        for seg in partials {
            let clockTime = formatClock(seg.startMs)
            lines.append("[\(clockTime)] \(seg.speakerID) [live]: \(seg.displayText)")
        }

        var joined = lines.joined(separator: "\n")
        if joined.count > Self.maximumTranscriptCharacters {
            joined = String(joined.suffix(Self.maximumTranscriptCharacters))
        }
        return joined
    }

    private func formatClock(_ milliseconds: Int) -> String {
        let value = max(0, milliseconds)
        return String(
            format: "%02d:%02d:%02d.%03d",
            value / 3_600_000,
            value / 60_000 % 60,
            value / 1_000 % 60,
            value % 1_000
        )
    }
}
