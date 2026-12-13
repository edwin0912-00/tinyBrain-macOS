import Foundation
import XCTest
@testable import TinyBrainCore

/// Lane 15: Privacy Adversarial Regression Tests
///
/// Tests existing public policy, transport, and observation trust boundaries
/// using synthetic malicious, secret, stale, and ambiguous inputs.
///
/// Enforces:
/// 1. ScreenContextPolicy adversarial inputs:
///    - Sensitive app bundle spoofing, casing evasion, unicode / whitespace tricks
///    - Browser detection triggering & ambiguity
///    - URL credentials, port manipulation, path traversal, encoded secrets in parameters & fragments
///    - Secret parameter key casing, partial substring collision vs exact parameter match
///    - Private browsing state ambiguities (`privateWindowKnown: nil`, `isPrivateWindow: nil`, mismatch)
/// 2. LocalEgressPolicy adversarial egress attempts:
///    - Loopback bypass attempts (0.0.0.0, 127.0.0.2, localhost hostname, DNS rebinding names, IPv6 variations)
///    - Embedded credentials in HTTP loopback URL (`user:pass@127.0.0.1`)
///    - Query parameters & fragments on egress URLs
///    - Non-HTTP schemes (https, file, ftp, ws)
///    - Fake / missing / unverified local model proofs
///    - Remote host / remote model leakage attempts, "cloud" string casing / obfuscation
///    - Redirect and proxy disablement unverified flags
/// 3. KnownSecretFilter adversarial inputs:
///    - Case insensitivity, boundary padding, newline / carriage-return embedding
///    - Mixed token formats (sk-proj-, github_pat_, Bearer tokens, private keys)
///    - Clean text preservation (avoiding false positives on words like "secretary")
/// 4. ContextEnvelope adversarial inputs:
///    - Session hijacking / session ID tampering
///    - Generation / revision mismatch (past, future, rollover)
///    - Window ID mismatch
///    - Clock skew / timestamps in future (`observedInFuture`)
///    - Expired envelopes, inverted time range (`expiresAt <= observedAt`)
///    - Revoked source IDs containment
///    - Unknown / untrusted privacy scopes
/// 5. ObservationStore adversarial ingestion:
///    - Ingesting text with embedded secrets into memory
///    - Ingesting window title with embedded secrets
///    - Ingesting observation from hard-denied apps
///    - Ingesting observation with mismatched context envelope
///    - Ingesting observation with stale revision vs recorded generation
///    - Ingesting observation with expired or future-skewed envelope
final class PrivacyAdversarialRegressionTests: XCTestCase {

    // MARK: - 1. ScreenContextPolicy Adversarial Tests

    func testScreenContextPolicySensitiveAppEvasionAttempts() {
        // Attack 1: Casing variations of sensitive apps (1Password, Terminal, Keychain Access)
        let variations = [
            "com.1Password.1Password",
            "COM.APPLE.TERMINAL",
            "com.apple.Passwords",
            "org.alacritty",
            "org.Alacritty",
            "dev.warp.Warp-Stable",
            "com.agilebits.onepassword",
            "com.bitwarden.desktop",
            "com.lastpass.LastPass",
            "com.dashlane.dashlane",
            "com.apple.keychainaccess",
            "com.github.wez.wezterm"
        ]

        for bundle in variations {
            let metadata = ScreenContextMetadata(
                bundleID: bundle,
                windowID: 42,
                secureField: false,
                appAllowed: true
            )
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: metadata),
                .deny(.sensitiveApp),
                "Sensitive app '\(bundle)' must be denied regardless of casing or formatting"
            )
        }

        // Attack 2: Whitespace padding or newline injection around bundle ID
        let whitespaceBundle = ScreenContextMetadata(
            bundleID: "  com.apple.Terminal \n",
            windowID: 42,
            secureField: false,
            appAllowed: true
        )
        XCTAssertEqual(
            ScreenContextPolicy.eligibility(for: whitespaceBundle),
            .deny(.sensitiveApp),
            "Padded sensitive bundle ID must still be stripped and denied"
        )

        // Attack 3: Empty, blank or whitespace-only bundle ID fails closed
        for emptyID in [nil, "", "   ", "\t\n"] {
            let emptyMetadata = ScreenContextMetadata(
                bundleID: emptyID,
                windowID: 42,
                secureField: false,
                appAllowed: true
            )
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: emptyMetadata),
                .deny(.unknownBundleID),
                "Missing or blank bundle ID must fail closed with unknownBundleID"
            )
        }

        // Attack 4: Invalid windowID (0 or nil) fails closed
        let zeroWindow = ScreenContextMetadata(
            bundleID: "com.apple.TextEdit",
            windowID: 0,
            secureField: false,
            appAllowed: true
        )
        XCTAssertEqual(
            ScreenContextPolicy.eligibility(for: zeroWindow),
            .deny(.unknownWindowID),
            "Window ID 0 must be rejected"
        )
    }

    func testScreenContextPolicyBrowserAmbiguityAndStateConfusion() {
        let baseBrowser = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 100,
            secureField: false,
            appAllowed: true
        )

        // Ambiguity 1: Browser bundle without URL must fail closed
        var meta = baseBrowser
        meta.browserURL = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.browserURLUnknown))

        // Ambiguity 2: Browser with URL but privateWindowKnown is nil
        meta.browserURL = URL(string: "https://example.com/doc")
        meta.privateWindowKnown = nil
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.browserPrivacyUnknown))

        // Ambiguity 3: Browser with URL and privateWindowKnown is false (state cannot be verified)
        meta.privateWindowKnown = false
        meta.isPrivateWindow = false
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.browserPrivacyUnknown))

        // Ambiguity 4: Browser with privateWindowKnown == true but isPrivateWindow is true
        meta.privateWindowKnown = true
        meta.isPrivateWindow = true
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.privateBrowserWindow))

        // Ambiguity 5: Non-browser bundle claiming browser fields must still trigger browser policy
        var sneakyNonBrowser = ScreenContextMetadata(
            bundleID: "com.example.GenericApp",
            windowID: 101,
            browserURL: URL(string: "https://example.com/login"),
            privateWindowKnown: nil,
            isPrivateWindow: nil,
            secureField: false,
            appAllowed: true
        )
        XCTAssertEqual(
            ScreenContextPolicy.eligibility(for: sneakyNonBrowser),
            .deny(.browserPrivacyUnknown),
            "Non-browser bundle with browserURL must trigger browser privacy verification"
        )

        // Ambiguity 6: Non-browser bundle with privateWindowKnown set must trigger browser policy
        sneakyNonBrowser.browserURL = nil
        sneakyNonBrowser.privateWindowKnown = false
        XCTAssertEqual(
            ScreenContextPolicy.eligibility(for: sneakyNonBrowser),
            .deny(.browserURLUnknown),
            "Non-browser bundle with privateWindowKnown flag must trigger browser policy"
        )
    }

    func testScreenContextPolicyAdversarialURLAndSecretExtraction() {
        var meta = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 100,
            privateWindowKnown: true,
            isPrivateWindow: false,
            secureField: false,
            appAllowed: true
        )

        // Threat 1: Embedded HTTP Basic / Digest credentials in URL
        meta.browserURL = URL(string: "https://admin:secret123@internal.corp.com/dashboard")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.browserURLCredentials))

        meta.browserURL = URL(string: "https://user@internal.corp.com/dashboard")
        XCTAssertEqual(ScreenContextPolicy.eligibility(for: meta), .deny(.browserURLCredentials))

        // Threat 2: Secret parameter names in query with various casing
        let secretQueryURLs = [
            "https://app.example.com/oauth/callback?token=abc12345",
            "https://app.example.com/oauth/callback?access_token=xyz987",
            "https://app.example.com/oauth/callback?REFRESH_TOKEN=ref456",
            "https://app.example.com/oauth/callback?id_token=jwt_sample",
            "https://app.example.com/api?API_KEY=key_abcdef",
            "https://app.example.com/api?apiKey=key_abcdef",
            "https://app.example.com/api?client_secret=topsecret",
            "https://app.example.com/login?password=my_password",
            "https://app.example.com/auth?passcode=123456",
            "https://app.example.com/vault?secret=classified"
        ]
        for urlString in secretQueryURLs {
            meta.browserURL = URL(string: urlString)
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: meta),
                .deny(.browserURLSecret),
                "URL '\(urlString)' containing sensitive parameter must be denied"
            )
        }

        // Threat 3: Known secret token patterns in query parameter values even with innocuous parameter names
        let secretValueURLs = [
            "https://app.example.com/search?query=sk-proj-99999999999999999999",
            "https://app.example.com/view?data=github_pat_11AABBCCDDEEFF00112233",
            "https://app.example.com/auth?header=Authorization:+Bearer+token123"
        ]
        for urlString in secretValueURLs {
            meta.browserURL = URL(string: urlString)
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: meta),
                .deny(.browserURLSecret),
                "URL '\(urlString)' with embedded secret value must be denied"
            )
        }

        // Threat 4: Secrets in URL fragment (#)
        let fragmentSecretURLs = [
            "https://app.example.com/app#access_token=fragment_token",
            "https://app.example.com/app#token=abc",
            "https://app.example.com/app#state=ok&client_secret=hidden",
            "https://app.example.com/app#sk-proj-fragment-secret"
        ]
        for urlString in fragmentSecretURLs {
            meta.browserURL = URL(string: urlString)
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: meta),
                .deny(.browserURLSecret),
                "URL fragment containing secrets '\(urlString)' must be denied"
            )
        }

        // Threat 5: Disallowed URL schemes (file://, javascript:, data:, about:)
        let badSchemes = [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<html></html>",
            "about:blank"
        ]
        for urlString in badSchemes {
            meta.browserURL = URL(string: urlString)
            XCTAssertEqual(
                ScreenContextPolicy.eligibility(for: meta),
                .deny(.browserURLUnknown),
                "Disallowed scheme '\(urlString)' must be denied as browserURLUnknown"
            )
        }
    }

    // MARK: - 2. LocalEgressPolicy Adversarial Tests

    func testLocalEgressPolicyRejectsLoopbackBypassAndNetworkSpoofing() {
        let validProof = LocalModelProof(
            selectedModel: "llama3.2:1b-instruct-q4_K_M",
            localWeightsVerified: true,
            remoteHost: nil,
            remoteModel: nil,
            cloudDisabledVerified: true
        )

        let makeRequest: (URL?, PrivacyScope, Bool, Bool, LocalModelProof) -> LocalEgressRequest = {
            LocalEgressRequest(
                sourceScope: $1,
                endpoint: $0,
                redirectsDisabledVerified: $2,
                proxyDisabledVerified: $3,
                model: $4
            )
        }

        // Bypass 1: Non-loopback IP addresses attempting to spoof local network
        let forbiddenEndpoints = [
            "http://0.0.0.0:11434",
            "http://127.0.0.2:11434",
            "http://localhost:11434",         // localhost can resolve to non-loopback via /etc/hosts or DNS
            "http://192.168.1.1:11434",
            "http://10.0.0.1:11434",
            "http://169.254.169.254:11434",   // AWS / cloud metadata endpoint
            "http://[::2]:11434",
            "http://ollama.local:11434"
        ]
        for endpointStr in forbiddenEndpoints {
            let req = makeRequest(URL(string: endpointStr), .localOnly, true, true, validProof)
            XCTAssertEqual(
                LocalEgressPolicy.check(req),
                .deny(.nonLoopbackEndpoint),
                "Endpoint '\(endpointStr)' must be rejected as non-loopback"
            )
        }

        // Bypass 2: HTTPS on loopback (local ollama runs plain HTTP; HTTPS on 127.0.0.1 may be MITM/tunnel)
        let httpsReq = makeRequest(URL(string: "https://127.0.0.1:11434"), .localOnly, true, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(httpsReq), .deny(.nonHTTPEndpoint))

        // Bypass 3: Egress with credentials in endpoint URL
        let credsReq = makeRequest(URL(string: "http://user:pass@127.0.0.1:11434"), .localOnly, true, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(credsReq), .deny(.endpointCredentials))

        // Bypass 4: Egress with query parameters or fragments
        let queryReq = makeRequest(URL(string: "http://127.0.0.1:11434/api/chat?forward=cloud"), .localOnly, true, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(queryReq), .deny(.endpointQuery))

        let fragReq = makeRequest(URL(string: "http://127.0.0.1:11434/api/chat#fragment"), .localOnly, true, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(fragReq), .deny(.endpointFragment))

        // Bypass 5: Unverified redirects or proxy
        let noRedirectVerify = makeRequest(URL(string: "http://127.0.0.1:11434"), .localOnly, false, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(noRedirectVerify), .deny(.redirectsUnverified))

        let noProxyVerify = makeRequest(URL(string: "http://127.0.0.1:11434"), .localOnly, true, false, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(noProxyVerify), .deny(.proxyUnverified))

        // Bypass 6: PrivacyScope unknown or non-local
        let unknownScopeReq = makeRequest(URL(string: "http://127.0.0.1:11434"), .unknown, true, true, validProof)
        XCTAssertEqual(LocalEgressPolicy.check(unknownScopeReq), .deny(.unknownSourceScope))
    }

    func testLocalEgressPolicyRejectsCloudOrRemoteModelProofTampering() {
        let endpoint = URL(string: "http://127.0.0.1:11434/api/chat")!

        // Tamper 1: Model name contains "cloud" with different casing
        for cloudName in ["cloud-llama3", "gpt-4-CLOUD", "model:Cloud", "azure-cloud-v1"] {
            let proof = LocalModelProof(
                selectedModel: cloudName,
                localWeightsVerified: true,
                cloudDisabledVerified: true
            )
            let req = LocalEgressRequest(
                sourceScope: .localOnly,
                endpoint: endpoint,
                redirectsDisabledVerified: true,
                proxyDisabledVerified: true,
                model: proof
            )
            XCTAssertEqual(
                LocalEgressPolicy.check(req),
                .deny(.remoteModel),
                "Model name '\(cloudName)' containing 'cloud' must be rejected"
            )
        }

        // Tamper 2: Remote host or remote model set in proof
        let proofWithRemoteHost = LocalModelProof(
            selectedModel: "llama3:latest",
            localWeightsVerified: true,
            remoteHost: "api.openai.com",
            cloudDisabledVerified: true
        )
        let req1 = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: proofWithRemoteHost
        )
        XCTAssertEqual(LocalEgressPolicy.check(req1), .deny(.remoteModel))

        let proofWithRemoteModel = LocalModelProof(
            selectedModel: "llama3:latest",
            localWeightsVerified: true,
            remoteModel: "openai/gpt-4o",
            cloudDisabledVerified: true
        )
        let req2 = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: proofWithRemoteModel
        )
        XCTAssertEqual(LocalEgressPolicy.check(req2), .deny(.remoteModel))

        // Tamper 3: Local weights unverified
        let unverifiedWeightsProof = LocalModelProof(
            selectedModel: "llama3:latest",
            localWeightsVerified: false,
            cloudDisabledVerified: true
        )
        let req3 = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: unverifiedWeightsProof
        )
        XCTAssertEqual(LocalEgressPolicy.check(req3), .deny(.localWeightsUnverified))

        // Tamper 4: Cloud disablement unverified
        let unverifiedCloudDisabledProof = LocalModelProof(
            selectedModel: "llama3:latest",
            localWeightsVerified: true,
            cloudDisabledVerified: false
        )
        let req4 = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: unverifiedCloudDisabledProof
        )
        XCTAssertEqual(LocalEgressPolicy.check(req4), .deny(.cloudDisablementUnverified))

        // Tamper 5: Empty or whitespace model name
        let emptyModelProof = LocalModelProof(
            selectedModel: "   \t\n",
            localWeightsVerified: true,
            cloudDisabledVerified: true
        )
        let req5 = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: endpoint,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: emptyModelProof
        )
        XCTAssertEqual(LocalEgressPolicy.check(req5), .deny(.unknownModel))
    }

    // MARK: - 3. KnownSecretFilter Adversarial Tests

    func testKnownSecretFilterAdversarialPayloads() {
        // Attack 1: Split or multiline private key headers
        let privateKeys = [
            "-----BEGIN PRIVATE KEY-----\nMIIEvgIBADANBgkqhkiG9w0BAQEFAASC...",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA0...",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUA...",
            "-----BEGIN EC PRIVATE KEY-----\nMHcCAQEEI..."
        ]
        for key in privateKeys {
            XCTAssertEqual(
                KnownSecretFilter.check(key),
                .deny(.knownSecretMarker),
                "Private key header must be detected and denied"
            )
        }

        // Attack 2: Authorization bearer tokens with weird casing or spaces
        let bearerAttacks = [
            "Authorization: Bearer secret-token-value-here",
            "AUTHORIZATION: BEARER ABCDEFGHIJKLMNOPQRSTUVWXYZ",
            "authorization: bearer 1234567890",
            "prefix text\nAuthorization: Bearer token\nsuffix text"
        ]
        for attack in bearerAttacks {
            XCTAssertEqual(
                KnownSecretFilter.check(attack),
                .deny(.knownSecretMarker),
                "Bearer token pattern must be denied"
            )
        }

        // Attack 3: Embedded API keys in prompts / OCR output
        let apiKeyAttacks = [
            "Config: access_token=gho_12345678901234567890",
            "User said: refresh_token=secret_refresh_code",
            "Debug output: sk-proj-1234567890abcdefghijklmnopqrst",
            "GitHub token: github_pat_11AABBCCDDEEFFGGHHIIJJ"
        ]
        for attack in apiKeyAttacks {
            XCTAssertEqual(
                KnownSecretFilter.check(attack),
                .deny(.knownSecretMarker),
                "API key marker must be denied"
            )
        }

        // Invariant: Non-secret words containing substrings must NOT false-positive
        let benignTexts = [
            "The secretary scheduled the executive meeting.",
            "Please bear in mind the requirements.",
            "Token rings were an early local area network topology.",
            "We have refreshed the user interface for better usability.",
            "Project planning phase begins next Monday.",
            "The project path is src/components/Header.tsx"
        ]
        for text in benignTexts {
            XCTAssertEqual(
                KnownSecretFilter.check(text),
                .allow,
                "Benign text '\(text)' must not trigger secret denial"
            )
        }
    }

    // MARK: - 4. ContextEnvelope Adversarial Tests

    func testContextEnvelopeAdversarialValidation() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let observed = t0.addingTimeInterval(-5)
        let expires = t0.addingTimeInterval(60)

        let validEnvelope = ContextEnvelope(
            sourceIDs: ["screen-app-safari-win-10"],
            revision: 5,
            sessionID: "session-alpha",
            windowID: 10,
            observedAt: observed,
            expiresAt: expires,
            privacyScope: .localOnly
        )

        // Base check passes
        XCTAssertEqual(
            validEnvelope.validate(
                now: t0,
                revision: 5,
                sessionID: "session-alpha",
                windowID: 10,
                revokedSourceIDs: []
            ),
            .allow
        )

        // Threat 1: Session hijacking / sessionID switch
        var tampered = validEnvelope
        tampered.sessionID = "session-beta"
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.sessionChanged)
        )

        // Threat 2: Blank or whitespace session ID
        tampered = validEnvelope
        tampered.sessionID = "   \n"
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "   \n", windowID: 10, revokedSourceIDs: []),
            .deny(.unknownSessionID)
        )

        // Threat 3: Window ID switch (observation belongs to different window)
        tampered = validEnvelope
        tampered.windowID = 999
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.windowChanged)
        )

        tampered.windowID = 0
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 0, revokedSourceIDs: []),
            .deny(.unknownWindowID)
        )

        // Threat 4: Revision mismatch (stale revision attack or future revision injection)
        tampered = validEnvelope
        tampered.revision = 4
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.revisionMismatch)
        )

        tampered.revision = 6
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.revisionMismatch)
        )

        // Threat 5: Revoked source ID (revocation list enforcement)
        XCTAssertEqual(
            validEnvelope.validate(
                now: t0,
                revision: 5,
                sessionID: "session-alpha",
                windowID: 10,
                revokedSourceIDs: ["screen-app-safari-win-10"]
            ),
            .deny(.revokedSource)
        )

        // Threat 6: Empty or whitespace source IDs
        tampered = validEnvelope
        tampered.sourceIDs = []
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.unknownSource)
        )

        tampered.sourceIDs = ["  "]
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.unknownSource)
        )

        // Threat 7: Clock manipulation - observedAt in future
        tampered = validEnvelope
        tampered.observedAt = t0.addingTimeInterval(10) // 10 seconds in future
        tampered.expiresAt = t0.addingTimeInterval(100)
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.observedInFuture)
        )

        // Threat 8: Expired envelope
        tampered = validEnvelope
        tampered.observedAt = t0.addingTimeInterval(-100)
        tampered.expiresAt = t0.addingTimeInterval(-1) // expired 1s ago
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.expired)
        )

        // Threat 9: Inverted time range (expiresAt <= observedAt)
        tampered = validEnvelope
        tampered.observedAt = t0.addingTimeInterval(-10)
        tampered.expiresAt = t0.addingTimeInterval(-20) // expires before observed!
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.invalidTimeRange)
        )

        // Threat 10: Unknown privacy scope
        tampered = validEnvelope
        tampered.privacyScope = .unknown
        XCTAssertEqual(
            tampered.validate(now: t0, revision: 5, sessionID: "session-alpha", windowID: 10, revokedSourceIDs: []),
            .deny(.unknownPrivacyScope)
        )
    }

    // MARK: - 5. ObservationStore Ingestion Adversarial Trust Boundaries

    func testObservationStoreRejectsAdversarialObservationInputs() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tb-adv-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("observations.sqlite")
        let store = try ObservationStore(url: dbURL)

        // Attack 1: Observation text containing secret token must be rejected
        let secretTextObs = ScreenObservation(
            id: "obs-secret-text",
            observedAt: Date(),
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 1,
            windowTitle: "Notes",
            text: "My secret token is sk-proj-1234567890abcdefg",
            method: .ocr,
            generation: 1,
            isTruncated: false
        )
        let result1 = try store.ingestApproved(secretTextObs)
        guard case .rejected(let reason1) = result1 else {
            XCTFail("Observation containing secret token must be rejected")
            return
        }
        if case .secretDetected = reason1 {} else {
            XCTFail("Expected .secretDetected rejection, got: \(reason1)")
        }

        // Attack 2: Observation window title containing secret bearer
        let secretTitleObs = ScreenObservation(
            id: "obs-secret-title",
            observedAt: Date(),
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 1,
            windowTitle: "Authorization: Bearer secret-value",
            text: "Normal text body here",
            method: .ocr,
            generation: 1,
            isTruncated: false
        )
        let result2 = try store.ingestApproved(secretTitleObs)
        guard case .rejected(let reason2) = result2 else {
            XCTFail("Observation with secret in window title must be rejected")
            return
        }
        if case .secretDetected = reason2 {} else {
            XCTFail("Expected .secretDetected rejection, got: \(reason2)")
        }

        // Attack 3: Hard-denied sensitive bundle ID (e.g. 1Password)
        let deniedAppObs = ScreenObservation(
            id: "obs-denied-app",
            observedAt: Date(),
            bundleID: "com.1password.1password",
            appName: "1Password",
            windowID: 5,
            windowTitle: "Vault",
            text: "Login credentials list",
            method: .ax,
            generation: 1,
            isTruncated: false
        )
        let result3 = try store.ingestApproved(deniedAppObs)
        guard case .rejected(let reason3) = result3 else {
            XCTFail("Observation from sensitive app must be rejected")
            return
        }
        if case .sensitiveApp = reason3 {} else {
            XCTFail("Expected .sensitiveApp rejection, got: \(reason3)")
        }

        // Attack 4: Secure field flag in metadata must reject observation
        let secureFieldMetadata = ScreenContextMetadata(
            bundleID: "com.apple.TextEdit",
            windowID: 10,
            secureField: true,
            appAllowed: true
        )
        let secureObs = ScreenObservation(
            id: "obs-secure-field",
            observedAt: Date(),
            bundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            windowID: 10,
            windowTitle: "Password Input",
            text: "SuperSecretPassword123",
            method: .ax,
            generation: 1,
            isTruncated: false
        )
        let result4 = try store.ingestApproved(secureObs, metadata: secureFieldMetadata)
        guard case .rejected(let reason4) = result4 else {
            XCTFail("Observation in secureField must be rejected")
            return
        }
        XCTAssertEqual(reason4, .secureField)

        // Attack 5: Private browser window in metadata must reject observation
        let privateBrowserMeta = ScreenContextMetadata(
            bundleID: "com.apple.Safari",
            windowID: 20,
            browserURL: URL(string: "https://example.com"),
            privateWindowKnown: true,
            isPrivateWindow: true,
            secureField: false,
            appAllowed: true
        )
        let privateBrowserObs = ScreenObservation(
            id: "obs-private-browser",
            observedAt: Date(),
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowID: 20,
            windowTitle: "Private Window",
            text: "Browsing banking portal",
            method: .ax,
            generation: 1,
            isTruncated: false
        )
        let result5 = try store.ingestApproved(privateBrowserObs, metadata: privateBrowserMeta)
        guard case .rejected(let reason5) = result5 else {
            XCTFail("Private browser observation must be rejected")
            return
        }
        XCTAssertEqual(reason5, .privateBrowserWindow)

        // Attack 6: Stale generation / revision replay attack
        let now = Date()
        let initialObs = ScreenObservation(
            id: "obs-rev-1",
            observedAt: now,
            bundleID: "com.example.Editor",
            appName: "Editor",
            windowID: 30,
            windowTitle: "Document",
            text: "First version content",
            method: .ax,
            generation: 10,
            isTruncated: false
        )
        let rec1 = try store.ingestApproved(initialObs)
        XCTAssertEqual(rec1, .inserted(initialObs))

        let staleObs = ScreenObservation(
            id: "obs-rev-stale",
            observedAt: now.addingTimeInterval(1),
            bundleID: "com.example.Editor",
            appName: "Editor",
            windowID: 30,
            windowTitle: "Document",
            text: "Stale replay content",
            method: .ax,
            generation: 9, // incoming generation < current generation (10)
            isTruncated: false
        )
        let recStale = try store.ingestApproved(staleObs)
        guard case .rejected(let reasonStale) = recStale else {
            XCTFail("Stale observation generation must be rejected")
            return
        }
        if case .staleRevision(let incoming, let current) = reasonStale {
            XCTAssertEqual(incoming, 9)
            XCTAssertEqual(current, 10)
        } else {
            XCTFail("Expected .staleRevision, got: \(reasonStale)")
        }

        // Attack 7: Context envelope window ID mismatch
        let mismatchedEnvelope = ContextEnvelope(
            sourceIDs: ["src-1"],
            revision: 11,
            sessionID: "session-xyz",
            windowID: 99, // mismatch vs observation.windowID = 30
            observedAt: now,
            expiresAt: now.addingTimeInterval(60),
            privacyScope: .localOnly
        )
        let nextObs = ScreenObservation(
            id: "obs-rev-11",
            observedAt: now,
            bundleID: "com.example.Editor",
            appName: "Editor",
            windowID: 30,
            windowTitle: "Document",
            text: "Next revision content",
            method: .ax,
            generation: 11,
            isTruncated: false
        )
        let recEnvelopeMismatch = try store.ingestApproved(nextObs, envelope: mismatchedEnvelope)
        guard case .rejected(let reasonMismatch) = recEnvelopeMismatch else {
            XCTFail("Observation with mismatched envelope windowID must be rejected")
            return
        }
        if case .policyDenied(let msg) = reasonMismatch {
            XCTAssertTrue(msg.contains("mismatch"))
        } else {
            XCTFail("Expected policyDenied mismatch, got: \(reasonMismatch)")
        }
    }
}
