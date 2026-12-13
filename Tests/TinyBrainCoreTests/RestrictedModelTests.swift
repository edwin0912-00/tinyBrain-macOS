import XCTest
@testable import TinyBrainCore

final class RestrictedModelTests:XCTestCase {
    func testKnownSecretIsRefusedEvenWithAllowedLocalProof() async {
        let proof = LocalEgressRequest(sourceScope:.localOnly,endpoint:URL(string:"http://127.0.0.1:11434/api/chat"),redirectsDisabledVerified:true,proxyDisabledVerified:true,model:LocalModelProof(selectedModel:"fixture",localWeightsVerified:true,cloudDisabledVerified:true))
        do {
            _ = try await LocalModel.generateRestricted(model:"fixture",system:"fixture",prompt:"-----BEGIN PRIVATE KEY----- fixture",proof:proof)
            XCTFail("Known secret marker must suppress request")
        } catch { XCTAssertTrue(error.localizedDescription.contains("секрету")) }
    }
    func testRestrictedPromptIsRefusedBeforeNetworkWithoutLocalProof() async {
        let proof = LocalEgressRequest(sourceScope:.localOnly,endpoint:URL(string:"http://127.0.0.1:11434/api/chat"),redirectsDisabledVerified:true,proxyDisabledVerified:true,model:LocalModelProof(selectedModel:"fixture",localWeightsVerified:true,cloudDisabledVerified:false))
        do {
            _ = try await LocalModel.generateRestricted(model:"fixture",system:"fixture",prompt:"PRIVATE FIXTURE MUST NOT BE SENT",proof:proof)
            XCTFail("Missing daemon proof must refuse before network")
        } catch { XCTAssertTrue(error.localizedDescription.contains("заблокована")) }
    }
    func testProofCannotBeReusedForDifferentModelOrEndpoint() async {
        let proof = LocalEgressRequest(sourceScope:.localOnly,endpoint:URL(string:"http://127.0.0.1:1/api/chat"),redirectsDisabledVerified:true,proxyDisabledVerified:true,model:LocalModelProof(selectedModel:"fixture",localWeightsVerified:true,cloudDisabledVerified:true))
        do {
            _ = try await LocalModel.generateRestricted(model:"other",system:"fixture",prompt:"PRIVATE FIXTURE MUST NOT BE SENT",proof:proof)
            XCTFail("A mismatched proof must refuse before network")
        } catch { XCTAssertTrue(error.localizedDescription.contains("іншому")) }
    }

    func testLegacyFacadeDelegatesRestrictedCallToInjectedCoordinator() async throws {
        let model = "gemma4:e2b-it-qat"
        let fallback = URL(string: "http://127.0.0.1:11434")!
        let proofURL = fallback.appendingPathComponent("api/chat")
        TestURLProtocolStub.reset()
        TestURLProtocolStub.setHandler { request in
            guard let url = request.url else { throw URLError(.badURL) }
            switch url.path {
            case "/api/status":
                return (200, try JSONSerialization.data(withJSONObject: ["cloud": ["disabled": true]]), [:])
            case "/api/show":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "details": ["format": "gguf"], "model_info": ["general.architecture": "gemma4"]
                ]), [:])
            case "/api/chat":
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["content": "synthetic facade reply"]
                ]), [:])
            default:
                XCTFail("Unexpected facade request: \(url)")
                throw URLError(.badURL)
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestURLProtocolStub.self]
        configuration.connectionProxyDictionary = [:]
        configuration.httpShouldSetCookies = false
        let ownerVerifier = FacadeOwnerVerifierRecorder()
        let coordinator = LocalModelCoordinator(
            sessionConfiguration: configuration,
            trustedListenerVerifier: { endpoint in ownerVerifier.record(endpoint) }
        )
        let proof = LocalEgressRequest(
            sourceScope: .localOnly,
            endpoint: proofURL,
            redirectsDisabledVerified: true,
            proxyDisabledVerified: true,
            model: LocalModelProof(
                selectedModel: model,
                localWeightsVerified: true,
                cloudDisabledVerified: true
            )
        )

        let reply = try await LocalModel.generateRestricted(
            model: model,
            system: "synthetic system text",
            prompt: "synthetic facade prompt",
            proof: proof,
            coordinator: coordinator
        )

        XCTAssertEqual(reply, "synthetic facade reply")
        XCTAssertEqual(
            TestURLProtocolStub.recordedRequests.compactMap(\.url),
            [fallback.appendingPathComponent("api/status"), fallback.appendingPathComponent("api/show"), proofURL]
        )
        XCTAssertEqual(ownerVerifier.endpoints, [fallback])
    }
}

private final class FacadeOwnerVerifierRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEndpoints: [URL] = []

    var endpoints: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEndpoints
    }

    func record(_ endpoint: URL) {
        lock.lock()
        recordedEndpoints.append(endpoint)
        lock.unlock()
    }
}
