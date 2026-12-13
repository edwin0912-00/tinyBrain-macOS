import Foundation
import XCTest
@testable import TinyBrainCore

final class ScreenObservationPromoterTests: XCTestCase {
    func testPromotesLiteralTextWithLocalSourceAndProvenance() throws {
        let value = observation(text: "Project status: ready.", method: .ocr, truncated: true)

        let candidate = try XCTUnwrap(ScreenObservationPromoter.makeCandidate(from: value))

        XCTAssertEqual(candidate.sourcePath, "tinybrain://screen-observation/com.example.editor")
        XCTAssertEqual(candidate.sourceBundleID, value.bundleID)
        XCTAssertEqual(candidate.sourceObservationID, value.id)
        XCTAssertEqual(candidate.observedAt, value.observedAt)
        XCTAssertEqual(candidate.title, "Screen observation — Editor — Sprint plan")
        XCTAssertTrue(candidate.body.hasPrefix("Observation (not an approved decision)."))
        XCTAssertTrue(candidate.body.contains("Source app: Editor (com.example.editor)"))
        XCTAssertTrue(candidate.body.contains("Window: Sprint plan (ID 12)"))
        XCTAssertTrue(candidate.body.contains("Capture method: ocr"))
        XCTAssertTrue(candidate.body.contains("Text completeness: truncated"))
        XCTAssertTrue(candidate.body.hasSuffix("Literal observed text:\nProject status: ready."))
        XCTAssertEqual(KnownSecretFilter.check(candidate.body), .allow)
    }

    func testRejectsUnsafeOrUnverifiableObservationProvenance() {
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(text: " ")))

        var badHash = observation(text: "Visible text")
        badHash.contentHash = "tampered"
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: badHash))

        var zeroWindow = observation(text: "Visible text")
        zeroWindow.windowID = 0
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: zeroWindow))

        var zeroGeneration = observation(text: "Visible text")
        zeroGeneration.generation = 0
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: zeroGeneration))

        var future = observation(text: "Visible text")
        future.observedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: future, now: Date(timeIntervalSince1970: 1_000)))

        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: "Visible text", bundleID: "com.apple.Safari"
        )))
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: "Visible text", bundleID: "com.agilebits.onepassword"
        )))
    }

    func testBrowserPromotionRequiresExplicitVerifiedNormalWindow() throws {
        let value = observation(text: "Browser page text", bundleID: "com.apple.Safari")
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: value))

        let candidate = try XCTUnwrap(ScreenObservationPromoter.makeCandidate(from: value, browserVerified: true))
        XCTAssertTrue(candidate.browserVerified)
        XCTAssertTrue(candidate.body.contains("Browser privacy: normal window verified"))
    }

    func testRejectsKnownSecretsInTextOrWindowTitle() {
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: "Authorization: Bearer fixture-token"
        )))
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: "Visible text", title: "password=fixture-secret"
        )))
    }

    func testRejectsOCRFailureMessagesButKeepsOrdinaryOCRText() throws {
        let failures = [
            "Помилка оптичного розпізнавання (OCR): fixture failure",
            "OCR recognition failed: fixture failure",
            "OCR error: fixture failure"
        ]
        for failure in failures {
            XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: observation(text: failure, method: .ocr)))
        }

        XCTAssertNotNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: "The OCR error handling guide is open.", method: .ocr
        )))
        XCTAssertNotNil(ScreenObservationPromoter.makeCandidate(from: observation(
            text: failures[0], method: .ax
        )))
    }

    func testStableIdentityDeduplicatesRepeatedCapturesInMemory() throws {
        let firstObservation = observation(id: "capture-1", text: "Same visible text")
        var repeatedObservation = observation(id: "capture-2", text: "Same visible text")
        repeatedObservation.observedAt = firstObservation.observedAt.addingTimeInterval(5)
        repeatedObservation.contentHash = ScreenObservation.hash(repeatedObservation.text)

        let first = try XCTUnwrap(ScreenObservationPromoter.makeCandidate(from: firstObservation))
        let repeated = try XCTUnwrap(ScreenObservationPromoter.makeCandidate(from: repeatedObservation))
        XCTAssertEqual(first.id, repeated.id)
        XCTAssertNil(ScreenObservationPromoter.makeCandidate(from: repeatedObservation, existingCandidates: [first]))
    }

    private func observation(
        id: String = "capture-1",
        text: String,
        method: ScreenCaptureMethod = .ax,
        bundleID: String = "com.example.editor",
        title: String = "Sprint plan",
        truncated: Bool = false
    ) -> ScreenObservation {
        ScreenObservation(
            id: id,
            observedAt: Date(timeIntervalSince1970: 1_000),
            bundleID: bundleID,
            appName: "Editor",
            windowID: 12,
            windowTitle: title,
            text: text,
            method: method,
            generation: 1,
            isTruncated: truncated
        )
    }
}
