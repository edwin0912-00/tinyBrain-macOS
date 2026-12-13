import XCTest
@testable import TinyBrainCore

final class ScreenObservationTests: XCTestCase {
    func testContentHashAndWindowDeduplicationAreDeterministic() {
        let first = observation(text: "Visible fixture", windowID: 7)
        let repeated = observation(text: "Visible fixture", windowID: 7)
        XCTAssertEqual(first.contentHash, repeated.contentHash)
        XCTAssertTrue(first.isDuplicate(of: repeated))
        XCTAssertFalse(first.isDuplicate(of: observation(text: "Changed fixture", windowID: 7)))
        XCTAssertFalse(first.isDuplicate(of: observation(text: "Visible fixture", windowID: 8)))
        XCTAssertFalse(first.isDuplicate(of: observation(text: "Visible fixture", windowID: 7, title: "Changed title")))
    }

    func testObservationRoundTripsWithoutLosingProvenance() throws {
        let value = observation(text: "Visible fixture", windowID: 7)
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(ScreenObservation.self, from: data), value)
    }

    private func observation(text: String, windowID: UInt32, title: String = "Fixture") -> ScreenObservation {
        ScreenObservation(id: "fixture-id", observedAt: Date(timeIntervalSince1970: 1_000),
                          bundleID: "com.apple.TextEdit", appName: "TextEdit", windowID: windowID,
                          windowTitle: title, text: text, method: .ax, generation: 4,
                          isTruncated: false)
    }
}
