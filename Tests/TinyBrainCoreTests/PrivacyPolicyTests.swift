import XCTest
@testable import TinyBrainCore

final class PrivacyPolicyTests: XCTestCase {
    func testScreenContextFailsClosedAndAllowsTrustedFixtures() {
        let trusted = ScreenContextMetadata(bundleID: "com.apple.TextEdit", windowID: 7, secureField: false, appAllowed: true)
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: trusted), .allow)

        var value = trusted
        value.bundleID = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.unknownBundleID))
        value = trusted; value.windowID = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.unknownWindowID))
        value = trusted; value.appAllowed = false
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.appNotAllowed))
        value = trusted; value.secureField = true
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.secureField))

        value = trusted; value.bundleID = "com.apple.Safari"
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserURLUnknown))
        for bundleID in ["com.1password.1password", "com.apple.Terminal"] {
            value = trusted; value.bundleID = bundleID
            XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.sensitiveApp))
        }

        value = trusted; value.privateWindowKnown = false
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserURLUnknown))
        value.browserURL = URL(string: "https://example.test")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserPrivacyUnknown))
        value.privateWindowKnown = true; value.isPrivateWindow = true
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.privateBrowserWindow))
        value.isPrivateWindow = false
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .allow)

        value.browserURL = URL(string: "https://user:password@example.test")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserURLCredentials))
        value.browserURL = URL(string: "https://example.test/callback?access_token=fixture")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserURLSecret))
        value.browserURL = URL(string: "https://example.test/#github_pat_fixture")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: value), .deny(.browserURLSecret))
    }

    func testLocalEgressRequiresEveryLocalProof() {
        let proof = LocalModelProof(selectedModel: "fixture-model", localWeightsVerified: true, cloudDisabledVerified: true)
        let trusted = LocalEgressRequest(sourceScope: .localOnly, endpoint: URL(string: "http://127.0.0.1:11434/api/chat"),
                                         redirectsDisabledVerified: true, proxyDisabledVerified: true, model: proof)
        XCTAssertEqual(LocalEgressPolicy.check(trusted), .allow)

        var value = trusted
        value.sourceScope = .unknown
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.unknownSourceScope))
        value = trusted; value.endpoint = nil
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.missingEndpoint))
        value = trusted; value.endpoint = URL(string: "https://127.0.0.1")
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.nonHTTPEndpoint))
        value.endpoint = URL(string: "http://localhost:11434")
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.nonLoopbackEndpoint))
        value.endpoint = URL(string: "http://user:pass@127.0.0.1")
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.endpointCredentials))
        value.endpoint = URL(string: "http://127.0.0.1?q=1")
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.endpointQuery))
        value.endpoint = URL(string: "http://127.0.0.1#fragment")
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.endpointFragment))
        value = trusted; value.redirectsDisabledVerified = false
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.redirectsUnverified))
        value = trusted; value.proxyDisabledVerified = false
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.proxyUnverified))

        value = trusted; value.model.localWeightsVerified = false
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.localWeightsUnverified), "A selected model name is not proof of local execution")
        value = trusted; value.model.selectedModel = " "
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.unknownModel))
        value = trusted; value.model.remoteHost = "models.example"
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.remoteModel))
        value = trusted; value.model.remoteModel = "vendor/model"
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.remoteModel))
        value = trusted; value.model.selectedModel = "fixture:cloud"
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.remoteModel))
        value = trusted; value.model.cloudDisabledVerified = false
        XCTAssertEqual(LocalEgressPolicy.check(value), .deny(.cloudDisablementUnverified))
    }

    func testEnvelopeRejectsStaleChangedRevokedAndInvalidTime() {
        let now = Date(timeIntervalSince1970: 1_000)
        let trusted = ContextEnvelope(sourceIDs: ["source-1"], revision: 4, sessionID: "session-1", windowID: 7,
                                      observedAt: now.addingTimeInterval(-1), expiresAt: now.addingTimeInterval(30), privacyScope: .localOnly)
        func check(_ value: ContextEnvelope, revoked: Set<String> = []) -> PolicyDecision<ContextEnvelopeDenialReason> {
            value.validate(now: now, revision: 4, sessionID: "session-1", windowID: 7, revokedSourceIDs: revoked)
        }
        XCTAssertEqual(check(trusted), .allow)

        var value = trusted
        value.revision = 3
        XCTAssertEqual(check(value), .deny(.revisionMismatch))
        value = trusted; value.sessionID = "old-session"
        XCTAssertEqual(check(value), .deny(.sessionChanged))
        value = trusted; value.sessionID = " "
        XCTAssertEqual(check(value), .deny(.unknownSessionID))
        value = trusted; value.windowID = 8
        XCTAssertEqual(check(value), .deny(.windowChanged))
        value = trusted; value.windowID = 0
        XCTAssertEqual(check(value), .deny(.unknownWindowID))
        XCTAssertEqual(check(trusted, revoked: ["source-1"]), .deny(.revokedSource))
        value = trusted; value.observedAt = now.addingTimeInterval(1)
        XCTAssertEqual(check(value), .deny(.observedInFuture))
        value = trusted; value.expiresAt = now
        XCTAssertEqual(check(value), .deny(.expired))
        value = trusted; value.expiresAt = value.observedAt
        XCTAssertEqual(check(value), .deny(.invalidTimeRange))
        value = trusted; value.privacyScope = .unknown
        XCTAssertEqual(check(value), .deny(.unknownPrivacyScope))
    }

    func testKnownSecretMarkersSuppressWholeEvent() {
        XCTAssertEqual(KnownSecretFilter.check("ordinary fixture text"), .allow)
        XCTAssertEqual(KnownSecretFilter.check("Authorization: Bearer fixture-token"), .deny(.knownSecretMarker))
        XCTAssertEqual(KnownSecretFilter.check("-----BEGIN OPENSSH PRIVATE KEY-----"), .deny(.knownSecretMarker))
    }

    func testCommonCredentialShapesAreSuppressedWithoutMatchingOrdinaryWords() {
        let fixtures = [
            "AKIA" + String(repeating: "A", count: 16),
            "sk-ant-" + String(repeating: "a", count: 24),
            "ghp_" + String(repeating: "a", count: 24),
            "xoxb-" + String(repeating: "1", count: 24),
            "AIza" + String(repeating: "a", count: 35),
            "AWS_SECRET_ACCESS_KEY=" + String(repeating: "a", count: 40),
            "password=synthetic-value"
        ]
        for fixture in fixtures {
            XCTAssertEqual(KnownSecretFilter.check("synthetic \(fixture) example"), .deny(.knownSecretMarker))
        }
        XCTAssertEqual(KnownSecretFilter.check("We discussed AWS, Slack and GitHub access."), .allow)
    }

    func testContractsRoundTripThroughCodable() throws {
        let value = ScreenContextMetadata(bundleID: "com.example.Editor", windowID: 7, secureField: false, appAllowed: true)
        XCTAssertEqual(try JSONDecoder().decode(ScreenContextMetadata.self, from: JSONEncoder().encode(value)), value)
    }
}
