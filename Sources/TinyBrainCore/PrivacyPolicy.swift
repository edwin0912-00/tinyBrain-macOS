import Foundation

public enum PolicyDecision<Reason>: Codable, Equatable, Sendable
where Reason: Codable & Equatable & Sendable {
    case allow
    case deny(Reason)
}

public enum PrivacyScope: String, Codable, Equatable, Sendable { case localOnly, unknown }

public struct ScreenContextMetadata: Codable, Equatable, Sendable {
    public var bundleID: String?
    public var windowID: UInt32?
    public var browserURL: URL?
    /// `nil` means a non-browser window; a browser adapter must provide `false` when it cannot verify state.
    public var privateWindowKnown: Bool?
    public var isPrivateWindow: Bool?
    public var secureField: Bool
    public var appAllowed: Bool

    public init(bundleID: String?, windowID: UInt32?, browserURL: URL? = nil,
                privateWindowKnown: Bool? = nil, isPrivateWindow: Bool? = nil,
                secureField: Bool, appAllowed: Bool) {
        self.bundleID = bundleID; self.windowID = windowID; self.browserURL = browserURL
        self.privateWindowKnown = privateWindowKnown; self.isPrivateWindow = isPrivateWindow
        self.secureField = secureField; self.appAllowed = appAllowed
    }
}

public enum ScreenContextDenialReason: String, Codable, Equatable, Sendable {
    case unknownBundleID, unknownWindowID, sensitiveApp, appNotAllowed, secureField
    case browserURLUnknown, browserURLCredentials, browserURLSecret, browserPrivacyUnknown, privateBrowserWindow
}

public enum ScreenContextPolicy {
    private static let browserBundleFragments = [
        "com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac",
        "com.brave.browser", "company.thebrowser.browser", "com.operasoftware.opera",
        "com.vivaldi.vivaldi", "com.duckduckgo.macos.browser", "com.kagi.kagimacos"
    ]
    private static let hardDeniedBundleFragments = [
        "1password", "agilebits", "bitwarden", "lastpass", "dashlane", "keychainaccess",
        "com.apple.passwords", "com.apple.terminal", "iterm", "warp", "wezterm", "alacritty"
    ]
    private static let secretURLParameterNames: Set<String> = [
        "token", "access_token", "refresh_token", "id_token", "api_key", "apikey",
        "client_secret", "password", "passcode", "secret"
    ]

    public static func eligibility(for value: ScreenContextMetadata) -> PolicyDecision<ScreenContextDenialReason> {
        guard let rawBundleID = value.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBundleID.isEmpty else { return .deny(.unknownBundleID) }
        guard let windowID = value.windowID, windowID > 0 else { return .deny(.unknownWindowID) }
        let bundleID = rawBundleID.lowercased()
        guard !hardDeniedBundleFragments.contains(where: bundleID.contains) else { return .deny(.sensitiveApp) }
        guard value.appAllowed else { return .deny(.appNotAllowed) }
        guard !value.secureField else { return .deny(.secureField) }

        let isBrowser = browserBundleFragments.contains(where: bundleID.contains)
            || value.browserURL != nil || value.privateWindowKnown != nil || value.isPrivateWindow != nil
        guard isBrowser else { return .allow }
        guard let url = value.browserURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              !(url.host?.isEmpty ?? true) else { return .deny(.browserURLUnknown) }
        guard url.user == nil, url.password == nil else { return .deny(.browserURLCredentials) }
        guard !containsKnownSecret(in: url) else { return .deny(.browserURLSecret) }
        guard value.privateWindowKnown == true, value.isPrivateWindow != nil else { return .deny(.browserPrivacyUnknown) }
        guard value.isPrivateWindow == false else { return .deny(.privateBrowserWindow) }
        return .allow
    }

    // Known names and markers only; this does not claim universal credential detection.
    private static func containsKnownSecret(in url: URL) -> Bool {
        guard KnownSecretFilter.check(url.absoluteString) == .allow,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return true }
        if parts.queryItems?.contains(where: {
            if secretURLParameterNames.contains($0.name.lowercased()) { return true }
            guard let rawValue = $0.value else { return false }
            let normalizedValue = rawValue.replacingOccurrences(of: "+", with: " ")
            return KnownSecretFilter.check(rawValue) != .allow || KnownSecretFilter.check(normalizedValue) != .allow
        }) == true { return true }
        let fragment = (parts.fragment?.removingPercentEncoding ?? parts.fragment ?? "").lowercased()
        let normalizedFragment = fragment.replacingOccurrences(of: "+", with: " ")
        guard KnownSecretFilter.check(fragment) == .allow,
              KnownSecretFilter.check(normalizedFragment) == .allow else { return true }
        return fragment.split(separator: "&").contains {
            secretURLParameterNames.contains(String($0.split(separator: "=", maxSplits: 1)[0]).lowercased())
        }
    }
}

public struct LocalModelProof: Codable, Equatable, Sendable {
    public var selectedModel: String
    public var localWeightsVerified: Bool
    public var remoteHost: String?
    public var remoteModel: String?
    public var cloudDisabledVerified: Bool

    public init(selectedModel: String, localWeightsVerified: Bool, remoteHost: String? = nil,
                remoteModel: String? = nil, cloudDisabledVerified: Bool) {
        self.selectedModel = selectedModel; self.localWeightsVerified = localWeightsVerified
        self.remoteHost = remoteHost; self.remoteModel = remoteModel
        self.cloudDisabledVerified = cloudDisabledVerified
    }
}

public struct LocalEgressRequest: Codable, Equatable, Sendable {
    public var sourceScope: PrivacyScope
    public var endpoint: URL?
    public var redirectsDisabledVerified: Bool
    public var proxyDisabledVerified: Bool
    public var model: LocalModelProof

    public init(sourceScope: PrivacyScope, endpoint: URL?, redirectsDisabledVerified: Bool,
                proxyDisabledVerified: Bool, model: LocalModelProof) {
        self.sourceScope = sourceScope; self.endpoint = endpoint
        self.redirectsDisabledVerified = redirectsDisabledVerified
        self.proxyDisabledVerified = proxyDisabledVerified; self.model = model
    }
}

public enum LocalEgressDenialReason: String, Codable, Equatable, Sendable {
    case unknownSourceScope, missingEndpoint, nonHTTPEndpoint, nonLoopbackEndpoint
    case endpointCredentials, endpointQuery, endpointFragment, redirectsUnverified, proxyUnverified
    case unknownModel, remoteModel, localWeightsUnverified, cloudDisablementUnverified
}

public enum LocalEgressPolicy {
    public static func check(_ value: LocalEgressRequest) -> PolicyDecision<LocalEgressDenialReason> {
        guard value.sourceScope == .localOnly else { return .deny(.unknownSourceScope) }
        guard let endpoint = value.endpoint else { return .deny(.missingEndpoint) }
        guard endpoint.scheme?.lowercased() == "http" else { return .deny(.nonHTTPEndpoint) }
        guard ["127.0.0.1", "::1"].contains(endpoint.host ?? "") else { return .deny(.nonLoopbackEndpoint) }
        guard endpoint.user == nil, endpoint.password == nil else { return .deny(.endpointCredentials) }
        guard endpoint.query == nil else { return .deny(.endpointQuery) }
        guard endpoint.fragment == nil else { return .deny(.endpointFragment) }
        guard value.redirectsDisabledVerified else { return .deny(.redirectsUnverified) }
        guard value.proxyDisabledVerified else { return .deny(.proxyUnverified) }

        let model = value.model.selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { return .deny(.unknownModel) }
        guard value.model.remoteHost == nil, value.model.remoteModel == nil,
              !model.lowercased().contains("cloud") else { return .deny(.remoteModel) }
        guard value.model.localWeightsVerified else { return .deny(.localWeightsUnverified) }
        guard value.model.cloudDisabledVerified else { return .deny(.cloudDisablementUnverified) }
        return .allow
    }
}

public struct ContextEnvelope: Codable, Equatable, Sendable {
    public var sourceIDs: [String]
    public var revision: UInt64
    public var sessionID: String
    public var windowID: UInt32
    public var observedAt: Date
    public var expiresAt: Date
    public var privacyScope: PrivacyScope

    public init(sourceIDs: [String], revision: UInt64, sessionID: String, windowID: UInt32,
                observedAt: Date, expiresAt: Date, privacyScope: PrivacyScope) {
        self.sourceIDs = sourceIDs; self.revision = revision; self.sessionID = sessionID
        self.windowID = windowID; self.observedAt = observedAt; self.expiresAt = expiresAt
        self.privacyScope = privacyScope
    }
}

public enum ContextEnvelopeDenialReason: String, Codable, Equatable, Sendable {
    case unknownPrivacyScope, unknownSource, unknownSessionID, unknownWindowID
    case revisionMismatch, sessionChanged, windowChanged
    case revokedSource, invalidTimeRange, observedInFuture, expired
}

public extension ContextEnvelope {
    func validate(now: Date, revision expectedRevision: UInt64, sessionID expectedSessionID: String,
                  windowID expectedWindowID: UInt32, revokedSourceIDs: Set<String>) -> PolicyDecision<ContextEnvelopeDenialReason> {
        guard privacyScope == .localOnly else { return .deny(.unknownPrivacyScope) }
        guard !sourceIDs.isEmpty,
              sourceIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return .deny(.unknownSource) }
        guard !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .deny(.unknownSessionID) }
        guard windowID > 0 else { return .deny(.unknownWindowID) }
        guard revision == expectedRevision else { return .deny(.revisionMismatch) }
        guard sessionID == expectedSessionID else { return .deny(.sessionChanged) }
        guard windowID == expectedWindowID else { return .deny(.windowChanged) }
        guard !sourceIDs.contains(where: revokedSourceIDs.contains) else { return .deny(.revokedSource) }
        guard expiresAt > observedAt else { return .deny(.invalidTimeRange) }
        guard observedAt <= now else { return .deny(.observedInFuture) }
        guard expiresAt > now else { return .deny(.expired) }
        return .allow
    }
}

public enum KnownSecretDenialReason: String, Codable, Equatable, Sendable { case knownSecretMarker }

public enum KnownSecretFilter {
    // Known markers and common credential shapes; still not universal secret detection.
    private static let markers = [
        "-----begin private key-----", "-----begin rsa private key-----",
        "-----begin openssh private key-----", "-----begin ec private key-----",
        "authorization: bearer ", "access_token=", "refresh_token=", "sk-proj-", "github_pat_",
        "aws_secret_access_key=", "secret_access_key=", "api_key=", "apikey=",
        "client_secret=", "password=", "password:", "passwd=", "passwd:"
    ]
    private static let credentialPatterns = [
        #"(?<![a-z0-9])(?:akia|asia)[a-z0-9]{16}(?![a-z0-9])"#,
        #"sk-ant-[a-z0-9_-]{20,}"#,
        #"gh(?:p|o|u|s|r)_[a-z0-9]{20,}"#,
        #"xox(?:b|a|p|r|s)-[a-z0-9-]{20,}"#,
        #"aiza[a-z0-9_-]{35}"#
    ]

    public static func check(_ text: String) -> PolicyDecision<KnownSecretDenialReason> {
        let normalized = text.lowercased()
        let matched = markers.contains(where: normalized.contains) ||
            credentialPatterns.contains(where: { normalized.range(of: $0, options: .regularExpression) != nil })
        return matched ? .deny(.knownSecretMarker) : .allow
    }
}
