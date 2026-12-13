import Foundation

/// Literal promotion output. This deliberately is not a MemoryRecord or ImportBatch:
/// callers persist it only in the encrypted screen-knowledge vault, never plaintext BrainStore.
public struct ScreenObservationPromotionCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let body: String
    public let sourcePath: String
    public let sourceBundleID: String
    public let sourceObservationID: String
    public let observedAt: Date
    public let browserVerified: Bool
}

public enum ScreenObservationPromoter {
    public static let marker = "Observation (not an approved decision)."

    /// Creates a checked literal excerpt. The stable ID deduplicates repeated captures.
    /// Set `browserVerified` only after the capture controller verifies a normal browser window.
    public static func makeCandidate(
        from observation: ScreenObservation,
        browserVerified: Bool = false,
        existingCandidates: [ScreenObservationPromotionCandidate] = [],
        now: Date = Date()
    ) -> ScreenObservationPromotionCandidate? {
        let bundleID = observation.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let appName = observation.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowTitle = observation.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = observation.text

        guard !observation.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !bundleID.isEmpty, bundleID.split(separator: ".", omittingEmptySubsequences: false).count >= 2,
              bundleID.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).contains($0) }
              }),
              !appName.isEmpty, !windowTitle.isEmpty, observation.windowID > 0,
              observation.generation > 0, observation.observedAt.timeIntervalSince1970.isFinite,
              observation.observedAt <= now, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              // ponytail: mirrors the controller's current cap; raise both limits together if needed.
              text.count <= 12_000, observation.contentHash == ScreenObservation.hash(text),
              KnownSecretFilter.check(observation.id) == .allow,
              KnownSecretFilter.check(appName) == .allow,
              KnownSecretFilter.check(windowTitle) == .allow,
              KnownSecretFilter.check(text) == .allow,
              !isOCRFailure(text, method: observation.method) else { return nil }

        // Browser snapshots lack the URL/private-window evidence needed to revalidate them here.
        let metadata = ScreenContextMetadata(
            bundleID: bundleID,
            windowID: observation.windowID,
            secureField: false,
            appAllowed: true
        )
        let browserContextVerified: Bool
        switch ScreenContextPolicy.eligibility(for: metadata) {
        case .allow:
            browserContextVerified = false
        case .deny(.browserURLUnknown) where browserVerified:
            // The capture controller has verified the normal browser window; URL data is not retained here.
            browserContextVerified = true
        default:
            return nil
        }

        let sourcePath = "tinybrain://screen-observation/\(bundleID)"
        let identity = [
            bundleID,
            String(observation.windowID),
            windowTitle,
            observation.method.rawValue,
            observation.isTruncated ? "truncated" : "complete",
            observation.contentHash
        ].joined(separator: "\n")
        let id = ScreenObservation.hash(sourcePath + "\n" + identity)
        // ponytail: linear scan suits session-sized lists; index candidate IDs if volume grows.
        guard !existingCandidates.contains(where: { $0.id == id }) else { return nil }

        var provenance = [
            marker,
            "Source app: \(appName) (\(bundleID))",
            "Window: \(windowTitle) (ID \(observation.windowID))",
        ]
        if browserContextVerified { provenance.append("Browser privacy: normal window verified") }
        provenance += [
            "Capture method: \(observation.method.rawValue)",
            "Text completeness: \(observation.isTruncated ? "truncated" : "complete")",
            "Literal observed text:",
            text
        ]
        let body = provenance.joined(separator: "\n")
        guard KnownSecretFilter.check(body) == .allow else { return nil }

        return ScreenObservationPromotionCandidate(
            id: id,
            title: "Screen observation — \(appName) — \(windowTitle)",
            body: body,
            sourcePath: sourcePath,
            sourceBundleID: bundleID,
            sourceObservationID: observation.id,
            observedAt: observation.observedAt,
            browserVerified: browserContextVerified
        )
    }

    private static func isOCRFailure(_ text: String, method: ScreenCaptureMethod) -> Bool {
        guard method == .ocr,
              let firstLine = text.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        return firstLine.hasPrefix("помилка оптичного розпізнавання (ocr):")
            || firstLine.hasPrefix("ocr recognition failed:")
            || firstLine.hasPrefix("ocr error:")
    }
}
