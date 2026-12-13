import Foundation

/// Uses the coordinator's verified local Ollama route. No external-provider fallback.
public struct LocalModel {
    public static func models() async throws -> [String] {
        try await LocalModelCoordinator.shared.models()
    }
    public static func generate(model: String, system: String, prompt: String, json: Bool = false, timeout: TimeInterval = 40, maxTokens: Int = 450, contextWindow: Int = 4096) async throws -> String {
        try await LocalModelCoordinator.shared.generate(
            model: model,
            system: system,
            prompt: prompt,
            json: json,
            timeout: timeout,
            maxTokens: maxTokens,
            contextWindow: contextWindow
        )
    }
    public static func complete(model:String,prefix:String,after:String,dictionary:String = "",reference:String = "") async throws -> String {
        try await LocalModelCoordinator.shared.complete(
            model: model,
            prefix: prefix,
            after: after,
            dictionary: dictionary,
            reference: reference
        )
    }

    /// Restricted future screen context must pass a verified transport/model proof
    /// before any prompt is serialized or sent. A provider label is not proof.
    public static func generateRestricted(
        model: String,
        system: String,
        prompt: String,
        proof: LocalEgressRequest
    ) async throws -> String {
        try await generateRestricted(
            model: model,
            system: system,
            prompt: prompt,
            proof: proof,
            coordinator: .shared
        )
    }

    static func generateRestricted(
        model: String,
        system: String,
        prompt: String,
        proof: LocalEgressRequest,
        coordinator: LocalModelCoordinator
    ) async throws -> String {
        try await coordinator.generateRestricted(
            model: model,
            system: system,
            prompt: prompt,
            proof: proof
        )
    }
}
