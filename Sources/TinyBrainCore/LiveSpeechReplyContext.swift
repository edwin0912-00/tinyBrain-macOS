import Foundation

/// A bounded, in-memory view of finalized tinyVoice speech for one model reply.
public struct LiveSpeechReplyContext: Equatable, Sendable {
    public let text: String
    public let sessionID: String
    public let generation: Int

    private struct Receipt: Equatable, Sendable {
        let segmentID: String
        let revision: Int
        let digest: String
    }

    private let receipts: [Receipt]

    private init(text: String, sessionID: String, generation: Int, receipts: [Receipt]) {
        self.text = text
        self.sessionID = sessionID
        self.generation = generation
        self.receipts = receipts
    }

    /// Projects only recent finalized segments from the current active/paused session.
    public static func prepare(from snapshot: LiveSpeechSnapshot, now: Date = Date()) -> Self? {
        guard let sessionID = snapshot.sessionID,
              !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              snapshot.generation >= 0,
              snapshot.state == .streaming || snapshot.state == .paused,
              now.timeIntervalSince1970.isFinite else { return nil }

        var versions: [String: [Int: LiveSpeechSegment]] = [:]
        for segment in snapshot.finalizedSegments {
            guard isStructurallyValid(segment, sessionID: sessionID, generation: snapshot.generation) else {
                return nil
            }
            let receivedAt = segment.receivedAt.timeIntervalSince1970
            guard receivedAt.isFinite, segment.receivedAt <= now else { return nil }
            if let existing = versions[segment.segmentID]?[segment.revision] {
                guard digest(existing) == digest(segment) else { return nil }
                if segment.receivedAt < existing.receivedAt {
                    versions[segment.segmentID, default: [:]][segment.revision] = segment
                }
            } else {
                versions[segment.segmentID, default: [:]][segment.revision] = segment
            }
        }

        let selected = versions.values.compactMap { revisions in
            revisions.values.max { $0.revision < $1.revision }
        }.filter { segment in
            let age = now.timeIntervalSince(segment.receivedAt)
            return age.isFinite && age >= 0 && age < 120
                && !segment.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.sorted {
            if $0.endMs != $1.endMs { return $0.endMs < $1.endMs }
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.segmentID < $1.segmentID
        }

        let recent = Array(selected.suffix(20))
        guard !recent.isEmpty, recent.allSatisfy(isKnownSafe) else { return nil }

        let sourceStatus: String
        if snapshot.isStreamingASRActive {
            sourceStatus = "Source status: tinyVoice reports an active streaming ASR partial; this packet uses finalized segments only."
        } else if snapshot.totalPartialsEmitted > 0 {
            sourceStatus = "Source status: streaming ASR was observed; no partial is active and this packet uses finalized segments only."
        } else if snapshot.isReadingFinalizedOnly {
            sourceStatus = "Source status: finalized-only read; streaming ASR is not proven."
        } else {
            sourceStatus = "Source status: finalized transcript; streaming ASR is not proven."
        }
        func render(_ segments: [LiveSpeechSegment]) -> String {
            let lines = segments.map { segment in
                "[\(clockTime(segment.startMs))] \(segment.speakerID): \(segment.displayText)"
            }
            return ([
                "Observation (not an approved decision).",
                "Source: tinyVoice meeting transcript; finalized segments only.",
                sourceStatus
            ] + lines).joined(separator: "\n")
        }

        var usedSegments: [LiveSpeechSegment] = []
        for segment in recent.reversed() {
            let proposed = [segment] + usedSegments
            let proposedText = render(proposed)
            guard proposedText.count <= 4_000, proposedText.utf8.count <= 16_000 else {
                guard !usedSegments.isEmpty else { return nil }
                break
            }
            usedSegments = proposed
        }
        let text = render(usedSegments)
        guard !usedSegments.isEmpty, KnownSecretFilter.check(text) == .allow else { return nil }

        let receipts = usedSegments.map {
            Receipt(segmentID: $0.segmentID, revision: $0.revision, digest: digest($0))
        }
        return Self(text: text, sessionID: sessionID, generation: snapshot.generation, receipts: receipts)
    }

    /// Confirms the packet's session and used finalized segments are still unchanged.
    /// Elapsed time alone does not invalidate an already selected packet.
    public func isCurrent(in snapshot: LiveSpeechSnapshot) -> Bool {
        guard snapshot.sessionID == sessionID,
              snapshot.generation == generation,
              snapshot.state == .streaming || snapshot.state == .paused else { return false }

        let usedIDs = Set(receipts.map(\.segmentID))
        var versions: [String: [Int: LiveSpeechSegment]] = [:]
        for segment in snapshot.finalizedSegments where usedIDs.contains(segment.segmentID) {
            guard Self.isStructurallyValid(segment, sessionID: sessionID, generation: generation) else {
                return false
            }
            if let existing = versions[segment.segmentID]?[segment.revision] {
                guard Self.digest(existing) == Self.digest(segment) else { return false }
            } else {
                versions[segment.segmentID, default: [:]][segment.revision] = segment
            }
        }

        for receipt in receipts {
            guard let revisions = versions[receipt.segmentID],
                  let latest = revisions.values.max(by: { $0.revision < $1.revision }),
                  latest.revision == receipt.revision,
                  Self.digest(latest) == receipt.digest else { return false }
        }
        return true
    }

    private static func isStructurallyValid(
        _ segment: LiveSpeechSegment,
        sessionID: String,
        generation: Int
    ) -> Bool {
        !segment.isPartial
            && !segment.segmentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && segment.meetingID == sessionID
            && segment.generation == generation
            && segment.generation >= 0
            && segment.revision >= 0
            && segment.chunkIndex >= 0
            && segment.startMs >= 0
            && segment.endMs >= segment.startMs
            && segment.receivedAt.timeIntervalSince1970.isFinite
    }

    private static func isKnownSafe(_ segment: LiveSpeechSegment) -> Bool {
        [segment.speakerID, segment.displayText, segment.lane, segment.language ?? "", segment.sourceProvenance ?? ""]
            .allSatisfy { KnownSecretFilter.check($0) == .allow }
    }

    private static func digest(_ segment: LiveSpeechSegment) -> String {
        let fields = [
            frame(segment.segmentID), frame(segment.meetingID), frame(segment.speakerID),
            frame(segment.displayText), frame(String(segment.startMs)), frame(String(segment.endMs)),
            frame(segment.lane), optionalFrame(segment.language), optionalFrame(segment.sourceProvenance),
            frame(String(segment.chunkIndex)), frame(String(segment.generation))
        ]
        return MemoryRecord.digest(fields.joined())
    }

    private static func frame(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }

    private static func optionalFrame(_ value: String?) -> String {
        value.map { "1" + frame($0) } ?? "0:"
    }

    private static func clockTime(_ milliseconds: Int) -> String {
        String(
            format: "%02d:%02d:%02d.%03d",
            milliseconds / 3_600_000,
            milliseconds / 60_000 % 60,
            milliseconds / 1_000 % 60,
            milliseconds % 1_000
        )
    }
}
