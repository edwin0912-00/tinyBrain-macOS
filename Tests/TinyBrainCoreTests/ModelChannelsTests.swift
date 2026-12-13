import Foundation
import XCTest
@testable import TinyBrainCore

final class ModelChannelsTests: XCTestCase {
    func testDictionaryExpansionCannotTruncateCanonicalTermsPastOutputBounds() {
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput("alias",action:.complete,dictionary:[
            DictionaryEntry(term:String(repeating:"x",count:251),aliases:["alias"])
        ]))
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput("alias",action:.reply,dictionary:[
            DictionaryEntry(term:String(repeating:"x",count:2_501),aliases:["alias"])
        ]))
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput("alias",action:.complete,dictionary:[
            DictionaryEntry(term:"e"+String(repeating:"\u{0301}",count:1_000),aliases:["alias"])
        ]))
    }
    func testNeedContextCannotBecomeAnInsertableReply() throws {
        XCTAssertThrowsError(try ModelChannels.acceptReplyOutput("TINYBRAIN_NEEDS_CONTEXT", action: .reply))
        XCTAssertEqual(try ModelChannels.acceptReplyOutput("Зустрінемось завтра.", action: .reply), "Зустрінемось завтра.")
        XCTAssertEqual(try ModelChannels.acceptReplyOutput("контекст", action: .complete), "контекст")
        XCTAssertEqual(ModelChannels.replyEvidence(before: "Олена запросила мене на каву", context: ""), "Олена запросила мене на каву")
        XCTAssertEqual(ModelChannels.replyEvidence(before: "Олена запросила мене на каву", context: "Тест"), "Тест")
    }

    func testContextSeekingClarificationsCannotBecomeInsertableReplies() {
        let clarifications = [
            "Who should I reply to?",
            "Could you clarify who this response is for?",
            "Кому саме ця відповідь і в якому контексті розмови?",
            "Кому саме відповісти?",
            "Кому именно ответить и в каком контексте разговора?"
        ]
        for output in clarifications {
            XCTAssertThrowsError(
                try ModelChannels.acceptReplyOutput(output, action: .reply), output
            )
        }
    }

    func testOrdinaryReplyQuestionsRemainInsertable() throws {
        for output in [
            "Would tomorrow work for you?",
            "Чи зручно вам завтра?",
            "Вам удобно завтра?",
            "Олена вже пояснила, кому саме ця відповідь адресована.",
            "She asked, ‘Who should I reply to?’ and I said Sarah.",
            "Мы уже обсудили, кому именно ответить."
        ] {
            XCTAssertEqual(try ModelChannels.acceptReplyOutput(output, action: .reply), output)
        }
    }

    func testGeneratedWritingAndReplyOutputAppliesDictionaryThenChecksBoundsAndSecrets() throws {
        let dictionary = [DictionaryEntry(term: "tinyVoice", aliases: ["tv"])]
        XCTAssertEqual(
            try ModelChannels.finalizeGeneratedOutput("Use tv today.", action: .complete, dictionary: dictionary),
            "Use tinyVoice today."
        )
        XCTAssertEqual(
            try ModelChannels.finalizeGeneratedOutput("I can ask tv tomorrow.", action: .reply, dictionary: dictionary),
            "I can ask tinyVoice tomorrow."
        )

        let longCompletion = String(repeating: "canonical ", count: 40).trimmingCharacters(in: .whitespaces)
        let boundedCompletion = try ModelChannels.finalizeGeneratedOutput(
            longCompletion, action: .complete, dictionary: []
        )
        XCTAssertLessThanOrEqual(boundedCompletion.split(whereSeparator: \.isWhitespace).count, 8)
        XCTAssertLessThanOrEqual(boundedCompletion.count, 250)

        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput(
            "long", action: .complete,
            dictionary: [DictionaryEntry(term: longCompletion, aliases: ["long"])]
        ))
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput(
            "large", action: .reply,
            dictionary: [DictionaryEntry(term: String(repeating: "r", count: 2_600), aliases: ["large"])]
        ))

        let secret = "Authorization: Bearer synthetic-token"
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput(
            "safe", action: .reply,
            dictionary: [DictionaryEntry(term: secret, aliases: ["safe"])]
        ))
    }

    func testRawNeedContextMarkerIsRejectedBeforeDictionaryCanRewriteIt() {
        let marker = LocalAssistant.needsContextMarker
        let dictionary = [DictionaryEntry(term: "SAFE", aliases: [marker])]
        XCTAssertEqual(CompletionBlocks.applyDictionary(marker, entries: dictionary), "SAFE")
        XCTAssertThrowsError(try ModelChannels.finalizeGeneratedOutput(
            marker, action: .reply, dictionary: dictionary
        ))
    }

    func testRoutePolicyShowsOnlineChoicesAndUsesLocalOnlyAsFallback() {
        let local = ModelChoice(channel: .ollama, model: "gemma4:12b-it-qat", title: "Gemma")
        let claude = ModelChoice(channel: .claude, model: "haiku", title: "Claude Haiku")
        let codex = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")

        XCTAssertEqual(ModelRoutePolicy.visibleChoices([local, claude, codex]), [claude, codex])
        XCTAssertEqual(ModelRoutePolicy.visibleChoices([local]), [local])
        XCTAssertTrue(ModelRoutePolicy.visibleChoices([]).isEmpty)
    }

    func testRoutePolicyPrefersVerifiedDefaultsAndAvailableFallbacks() throws {
        let local = ModelChoice(channel: .ollama, model: "gemma4:12b-it-qat", title: "Gemma")
        let codexLuna = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        let codexCapable = ModelChoice(
            channel: .codex, model: "gpt-6-pro", title: "GPT-6 Pro", effectiveModel: "gpt-6-pro",
            capabilities: ModelCapabilities(reasoningEfforts: ["high"])
        )
        let codexUnconfirmed = ModelChoice(channel: .codex, model: "gpt-6-unknown", title: "Unknown")
        let opusAlias = ModelChoice(channel: .claude, model: "opus", title: "Claude Opus")
        let invalidOpus = ModelChoice(
            channel: .claude, model: "opus", title: "Unverified Claude Opus", effectiveModel: "claude-opus-future"
        )
        let opus = try ModelChannels.confirmedClaudeChoice(alias: "opus", effectiveModel: "claude-opus-4-8")
        let choices = [local, codexCapable, codexUnconfirmed, opusAlias, invalidOpus, opus, codexLuna]

        XCTAssertEqual(ModelRoutePolicy.recommendedFast(choices), codexLuna)
        XCTAssertEqual(ModelRoutePolicy.recommendedSmart(choices), opus)
        XCTAssertEqual(ModelRoutePolicy.recommendedFast([local, opus]), opus)
        XCTAssertEqual(ModelRoutePolicy.recommendedSmart([local, codexCapable]), codexCapable)
        XCTAssertEqual(ModelRoutePolicy.recommendedSmart([local, codexUnconfirmed]), codexUnconfirmed)
        XCTAssertEqual(ModelRoutePolicy.recommendedFast([local]), local)
        XCTAssertEqual(ModelRoutePolicy.recommendedSmart([local]), local)
        XCTAssertNil(ModelRoutePolicy.recommendedFast([]))
        XCTAssertNil(ModelRoutePolicy.recommendedSmart([]))
    }

    func testRoutePolicyMigratesLocalButLeavesMissingOnlineRouteUnavailable() throws {
        let local = ModelChoice(channel: .ollama, model: "gemma4:12b-it-qat", title: "Gemma")
        let codex = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        let choices = [local, codex]

        XCTAssertEqual(ModelRoutePolicy.resolved(saved: local.id, choices: choices, role: .fast), codex)
        XCTAssertEqual(ModelRoutePolicy.resolved(saved: codex.id, choices: choices, role: .smart), codex)
        XCTAssertEqual(ModelRoutePolicy.resolved(saved: nil, choices: [local], role: .fast), local)
        XCTAssertNil(ModelRoutePolicy.resolved(saved: "codex:gpt-6-removed", choices: choices, role: .fast))
        XCTAssertEqual(ModelRoutePolicy.resolved(saved: "ollama:removed", choices: choices, role: .fast), codex)
    }

    func testMemoryEvidencePacketSendsOnlyDisplayedExcerpts() throws {
        let record = MemoryRecord(title: "Aurora", body: "Погодили зустріч завтра о 10:00. PRIVATE_UNDISPLAYED_TAIL", kind: .meeting,
                                  sourcePath: "/private/fixture/segments.jsonl", sourceID: "secret-source")
        let hit = SearchHit(record: record, excerpt: "Погодили зустріч завтра о 10:00.")
        let packet = try MemoryEvidencePacket(question: "Коли зустріч?", sources: [hit])
        XCTAssertTrue(packet.providerPrompt.contains("Погодили зустріч завтра о 10:00."))
        XCTAssertFalse(packet.providerPrompt.contains("PRIVATE_UNDISPLAYED_TAIL"))
        XCTAssertFalse(packet.providerPrompt.contains("/private/fixture"))
        XCTAssertFalse(packet.providerPrompt.contains("secret-source"))
        XCTAssertEqual(packet.sources.count, 1)
        let longRecord = MemoryRecord(title: String(repeating: "T", count: 300), body: "fixture", kind: .note,
                                      sourcePath: "/fixture/long", sourceID: "long")
        let bounded = try MemoryEvidencePacket(question: "Why?", sources: [
            SearchHit(record: longRecord, excerpt: String(repeating: "E", count: 1_000))
        ])
        XCTAssertEqual(bounded.sources[0].title.count, 180)
        XCTAssertEqual(bounded.sources[0].excerpt.count, 800)
        XCTAssertThrowsError(try MemoryEvidencePacket(question: "Why?", sources: Array(repeating: hit, count: 7)))
        let oversizedGrapheme = "e" + String(repeating: "\u{0301}", count: 20_000)
        XCTAssertThrowsError(try MemoryEvidencePacket(question: "Why?", sources: [
            SearchHit(record: longRecord, excerpt: oversizedGrapheme)
        ]))
        XCTAssertThrowsError(try MemoryEvidencePacket(question: " ", sources: [hit]))
        XCTAssertThrowsError(try MemoryEvidencePacket(question: "Коли?", sources: []))
    }

    func testExternalEvidenceSecretIsRejectedBeforeCLI() async throws {
        let record = MemoryRecord(title: "Fixture", body: "Known secret marker", kind: .note,
                                  sourcePath: "/fixture/note", sourceID: "note")
        let packet = try MemoryEvidencePacket(question: "sk-proj-0123456789abcdefghijklmnop", sources: [
            SearchHit(record: record, excerpt: "Known secret marker")
        ])
        let choice = ModelChoice(channel: .claude, model: "sonnet", title: "Claude Sonnet 5", effectiveModel: "claude-sonnet-5")
        do {
            _ = try await ModelChannels.generateEvidence(using: choice, packet: packet)
            XCTFail("Known secret marker must block external execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
        }
    }

    func testLiveSyntheticEvidenceWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_EVIDENCE"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_EVIDENCE=1 for synthetic standard-speed evidence requests")
        }
        let record = MemoryRecord(title: "Synthetic meeting", body: "The team agreed to meet on Tuesday at ten.",
                                  kind: .meeting, sourcePath: "/fixture/meeting", sourceID: "meeting")
        let hits = [SearchHit(record: record, excerpt: record.body)]
        let packet = try MemoryEvidencePacket(question: "When did the team agree to meet?", sources: hits)
        let effective = try await ModelChannels.probeClaudeModel(alias: "haiku")
        let claude = try ModelChannels.confirmedClaudeChoice(alias: "haiku", effectiveModel: effective)
        let codex = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna", effectiveModel: "gpt-6-luna")
        for choice in [claude, codex] {
            let raw = try await ModelChannels.generateEvidence(using: choice, packet: packet)
            XCTAssertFalse(EvidenceQuotes.validate(raw, sources: hits).isEmpty, "\(choice.title): \(raw)")
        }
    }

    func testCodexVersionParsingRejectsMissingOrPartialVersion() {
        XCTAssertEqual(ModelChannels.codexVersion(Data("codex-cli 0.158.0-alpha.2.1".utf8)), [0, 158, 0])
        XCTAssertNil(ModelChannels.codexVersion(Data("codex-cli unknown".utf8)))
        XCTAssertNil(ModelChannels.codexVersion(Data("codex-cli 0.153".utf8)))
    }

    func testCodexExecutableResolutionCachesAndInvalidatesChangedBinary() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinybrain-codex-resolver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("codex-first")
        let second = root.appendingPathComponent("codex-second")
        let firstCalls = root.appendingPathComponent("first-calls")
        let secondCalls = root.appendingPathComponent("second-calls")
        try writeSyntheticCodex(at: first, version: "0.158.0", counter: firstCalls)
        try writeSyntheticCodex(at: second, version: "0.159.0", counter: secondCalls)

        let coldStarted = ProcessInfo.processInfo.systemUptime
        let initialResolution = await ModelChannels.resolveCodexExecutable(from: [first, second])
        let coldMilliseconds = Int((ProcessInfo.processInfo.systemUptime - coldStarted) * 1_000)
        XCTAssertEqual(initialResolution, second)
        XCTAssertEqual(try counterLines(at: firstCalls), 1)
        XCTAssertEqual(try counterLines(at: secondCalls), 1)

        let warmStarted = ProcessInfo.processInfo.systemUptime
        let cachedResolution = await ModelChannels.resolveCodexExecutable(from: [first, second])
        let warmMilliseconds = Int((ProcessInfo.processInfo.systemUptime - warmStarted) * 1_000)
        XCTAssertEqual(cachedResolution, second)
        XCTAssertEqual(try counterLines(at: firstCalls), 1, "A stable file identity should use the cached resolution")
        XCTAssertEqual(try counterLines(at: secondCalls), 1, "A stable file identity should use the cached resolution")

        let replacement = root.appendingPathComponent("codex-replacement")
        try writeSyntheticCodex(at: replacement, version: "0.200.0", counter: firstCalls)
        let originalAttributes = try FileManager.default.attributesOfItem(atPath: first.path)
        let replacementAttributes = try FileManager.default.attributesOfItem(atPath: replacement.path)
        XCTAssertNotEqual(
            (originalAttributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            (replacementAttributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
        XCTAssertEqual(originalAttributes[.size] as? NSNumber, replacementAttributes[.size] as? NSNumber)
        try FileManager.default.removeItem(at: first)
        try FileManager.default.moveItem(at: replacement, to: first)
        let refreshedResolution = await ModelChannels.resolveCodexExecutable(from: [first, second])
        XCTAssertEqual(refreshedResolution, first)
        XCTAssertEqual(try counterLines(at: firstCalls), 2)
        XCTAssertEqual(try counterLines(at: secondCalls), 2)
        print("SYNTHETIC_CODEX_RESOLVER cold_ms=\(coldMilliseconds) warm_ms=\(warmMilliseconds)")
    }

    private func writeSyntheticCodex(at executable: URL, version: String, counter: URL) throws {
        let quotedCounter = "'" + counter.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = """
            #!/bin/sh
            if [ "$1" = "--version" ]; then
              printf '%s\\n' "\(version)" >> \(quotedCounter)
              printf 'codex-cli %s\\n' "\(version)"
            else
              exit 2
            fi
            """
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    private func counterLines(at counter: URL) throws -> Int {
        try String(contentsOf: counter, encoding: .utf8).split(whereSeparator: \.isNewline).count
    }

    func testCodexCatalogFiltersHiddenAndNonTextModels() throws {
        let data = Data(#"{"id":1,"result":{"data":[{"model":"gpt-6-sol","displayName":"GPT-6 Sol","hidden":false,"inputModalities":["text","image"],"supportedReasoningEfforts":[{"reasoningEffort":"low","description":"Low"},{"reasoningEffort":"medium","description":"Medium"},{"reasoningEffort":"bad effort","description":"Ignored"}],"defaultReasoningEffort":"medium","serviceTiers":[{"id":"priority","name":"Fast","description":"Fast tier"}]},{"model":"hidden-model","hidden":true},{"model":"image-only","inputModalities":["image"]},{"model":"bad model","inputModalities":["text"]}]}}"#.utf8)
        let choices = try ModelChannels.parseCodexModels(data)
        XCTAssertEqual(choices, [
            ModelChoice(
                channel: .codex, model: "gpt-6-sol", title: "GPT-6 Sol", effectiveModel: "gpt-6-sol",
                capabilities: ModelCapabilities(
                    reasoningEfforts: ["low", "medium"], defaultReasoningEffort: "medium", fastServiceTier: "priority"
                )
            )
        ])
        XCTAssertThrowsError(try ModelChannels.parseCodexModels(Data(#"{"id":1,"error":{"message":"unavailable"}}"#.utf8)))
    }

    func testClaudeAuthNeedsExplicitLoggedInTrue() {
        XCTAssertTrue(ModelChannels.claudeAuthenticated(Data(#"{"loggedIn":true}"#.utf8)))
        XCTAssertFalse(ModelChannels.claudeAuthenticated(Data(#"{"loggedIn":false}"#.utf8)))
        XCTAssertFalse(ModelChannels.claudeAuthenticated(Data("logged in".utf8)))
    }

    func testClaudeAliasesStayUnknownUntilExplicitModelProbe() throws {
        let alias = ModelChoice(channel: .claude, model: "opus", title: "Claude Opus")
        XCTAssertNil(alias.effectiveModel)
        XCTAssertTrue(alias.capabilities.reasoningEfforts.isEmpty)
        XCTAssertFalse(alias.capabilities.supportsFast)

        let opus = try ModelChannels.confirmedClaudeChoice(alias: "opus", effectiveModel: "claude-opus-4-8")
        XCTAssertEqual(opus.effectiveModel, "claude-opus-4-8")
        XCTAssertEqual(opus.title, "Claude Opus 4.8")
        XCTAssertEqual(opus.capabilities.reasoningEfforts, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertTrue(opus.capabilities.supportsFast)

        let opus46 = try ModelChannels.confirmedClaudeChoice(alias: "opus", effectiveModel: "claude-opus-4-6")
        XCTAssertEqual(opus46.capabilities.reasoningEfforts, ["low", "medium", "high", "max"])
        XCTAssertFalse(opus46.capabilities.supportsFast)
        let opus47 = try ModelChannels.confirmedClaudeChoice(alias: "opus", effectiveModel: "claude-opus-4-7")
        XCTAssertTrue(opus47.capabilities.reasoningEfforts.contains("xhigh"))
        XCTAssertFalse(opus47.capabilities.supportsFast)

        let haiku = try ModelChannels.confirmedClaudeChoice(alias: "haiku", effectiveModel: "claude-haiku-4-5-20241022")
        XCTAssertEqual(haiku.title, "Claude Haiku 4.5")
        XCTAssertTrue(haiku.capabilities.reasoningEfforts.isEmpty)
        XCTAssertFalse(haiku.capabilities.supportsFast)
        XCTAssertThrowsError(try ModelChannels.confirmedClaudeChoice(alias: "haiku", effectiveModel: "claude-opus-4-8"))
    }

    func testClaudeProbeParsesOneEffectiveModelAndRejectsAmbiguousUsage() throws {
        let data = Data(#"{"type":"result","is_error":false,"result":"ok","modelUsage":{"claude-opus-4-8":{"inputTokens":1,"outputTokens":1}}}"#.utf8)
        XCTAssertEqual(try ModelChannels.parseClaudeEffectiveModel(data), "claude-opus-4-8")
        XCTAssertNoThrow(try ModelChannels.validateClaudeResponseModel(data, alias: "opus", expected: "claude-opus-4-8"))
        XCTAssertThrowsError(try ModelChannels.validateClaudeResponseModel(data, alias: "opus", expected: "claude-opus-4-7"))
        XCTAssertThrowsError(try ModelChannels.validateClaudeResponseModel(data, alias: "haiku", expected: nil))
        let ambiguous = Data(#"{"type":"result","modelUsage":{"claude-opus-4-8":{},"claude-haiku-4-5":{}}}"#.utf8)
        XCTAssertThrowsError(try ModelChannels.parseClaudeEffectiveModel(ambiguous))
    }

    func testUnsupportedEffortAndFastFailBeforeLaunchingAProvider() async throws {
        let codex = ModelChoice(
            channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna",
            effectiveModel: "gpt-6-luna", capabilities: ModelCapabilities(reasoningEfforts: ["low"])
        )
        do {
            _ = try await ModelChannels.generate(
                action: .reply, using: codex, before: "x", after: "", context: "", sources: [],
                style: .short, effort: "high"
            )
            XCTFail("Unsupported Codex effort must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("effort"))
        }

        let unknownClaude = ModelChoice(channel: .claude, model: "haiku", title: "Claude Haiku")
        do {
            _ = try await ModelChannels.generate(
                action: .reply, using: unknownClaude, before: "x", after: "", context: "", sources: [],
                style: .short, fast: true
            )
            XCTFail("Unresolved Claude aliases must not enable Fast")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Fast"))
        }

        let haiku = try ModelChannels.confirmedClaudeChoice(alias: "haiku", effectiveModel: "claude-haiku-4-5-20241022")
        do {
            _ = try await ModelChannels.generate(
                action: .reply, using: haiku, before: "x", after: "", context: "", sources: [],
                style: .short, effort: "low"
            )
            XCTFail("Claude Haiku does not advertise reasoning effort")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("effort"))
        }
        do {
            _ = try await ModelChannels.generate(
                action: .reply, using: haiku, before: "x", after: "", context: "", sources: [],
                style: .short, fast: true
            )
            XCTFail("Claude Haiku must reject Fast")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Fast"))
        }
    }

    func testCompleteOutputIsBoundedToEightWords() {
        let output = "one two three four five six seven eight nine ten"
        XCTAssertEqual(ModelChannels.bounded(output, action: .complete), "one two three four five six seven eight")
        XCTAssertEqual(ModelChannels.bounded(output, action: .reply), output)
    }

    func testLiveClaudeProbeWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_CLAUDE_MODEL"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_CLAUDE_MODEL=1 for one synthetic standard-speed model check")
        }
        let model = try await ModelChannels.probeClaudeModel(alias: "haiku")
        XCTAssertTrue(model.contains("claude-haiku"), model)
    }

    func testUnknownClaudeModelAndSecretNeverReachCLI() async {
        let unknown = ModelChoice(channel: .claude, model: "not-a-model", title: "Unknown")
        do {
            _ = try await ModelChannels.generateReply(using: unknown, before: "Привіт", after: "", context: "Олена запросила мене на каву завтра", sources: [], style: .short)
            XCTFail("Unknown Claude aliases must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("не перевірено"))
        }
        let accepted = ModelChoice(channel: .claude, model: "haiku", title: "Claude Haiku")
        do {
            _ = try await ModelChannels.generateReply(
                using: accepted, before: "sk-proj-0123456789abcdefghijklmnop", after: "",
                context: "Олена запросила мене на каву завтра", sources: [], style: .short
            )
            XCTFail("Known secret markers must be rejected before execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
        }
    }

    func testTaskTextRejectsSecretAndOversizedUTF8InputBeforeCLI() async {
        let choice = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna", effectiveModel: "gpt-6-luna")
        do {
            _ = try await ModelChannels.generateTaskText(
                using: choice, system: "Return JSON.", prompt: "sk-proj-0123456789abcdefghijklmnop"
            )
            XCTFail("Known secret markers must be rejected before execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("секрету"))
        }

        do {
            _ = try await ModelChannels.generateTaskText(
                using: choice, system: "Return JSON.", prompt: String(repeating: "😀", count: 17_000)
            )
            XCTFail("Oversized UTF-8 requests must be rejected before execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("великий"))
        }

        do {
            _ = try await ModelChannels.generateTaskText(
                using: choice, system: "Return JSON.", prompt: "{}", maximumOutputCharacters: 12_001
            )
            XCTFail("Output limits above the hard cap must be rejected before execution")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("відповіді"))
        }
    }

    func testTaskTextLeavesLocalGenerationInPlainTextModeByDefault() async throws {
        let local = ModelChoice(channel: .ollama, model: "gemma4:12b-it-qat", title: "Gemma")
        let answer = try await ModelChannels.generateTaskText(
            using: local,
            system: "Answer plainly.",
            prompt: "Synthetic check.",
            localGenerator: { _, _, _, json in json ? "JSON mode" : "plain text mode" }
        )

        XCTAssertEqual(answer, "plain text mode")
    }

    func testExternalFnPromptRejectsOversizedCombinedGraphemeBeforeCLI() async {
        let choice = ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna", effectiveModel: "gpt-6-luna")
        let giantGrapheme = "a" + String(repeating: "\u{0301}", count: 40_000)
        do {
            _ = try await ModelChannels.generate(
                action: .complete, using: choice, before: giantGrapheme,
                after: "", context: "", sources: [], style: .natural
            )
            XCTFail("Oversized UTF-8 caret context must be rejected before any CLI request")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("завеликий"))
        }
    }

    func testCancelledModelCommandStopsPromptly() async throws {
        let started = Date()
        let task = Task {
            try await ModelChannels.run(
                URL(fileURLWithPath: "/bin/sleep"), args: ["30"], timeout: 10,
                timing: (channel: .codex, model: "gpt-6-luna")
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled command should not return a model response")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    func testCodexReplyDisablesAgentToolsAndRejectsToolEvents() throws {
        let args = ModelChannels.codexReplyArguments(model: "gpt-6-luna", effort: "high", fastTier: "priority")
        for tool in ["shell_tool", "unified_exec", "code_mode", "code_mode_only", "code_mode_host", "computer_use", "view_image", "apps", "multi_agent"] {
            XCTAssertTrue(args.enumerated().contains { $0.element == "--disable" && args.indices.contains($0.offset + 1) && args[$0.offset + 1] == tool })
        }
        XCTAssertTrue(args.contains("model_reasoning_effort=\"high\""))
        XCTAssertTrue(args.contains("service_tier=\"priority\""))
        let standardArgs = ModelChannels.codexReplyArguments(model: "gpt-6-luna")
        XCTAssertFalse(standardArgs.contains { $0.hasPrefix("model_reasoning_effort=") || $0.hasPrefix("service_tier=") })

        let claudeStandard = ModelChannels.claudeReplyArguments(model: "haiku")
        XCTAssertFalse(claudeStandard.contains("--effort"))
        XCTAssertFalse(claudeStandard.contains("--settings"))
        let claudeFast = ModelChannels.claudeReplyArguments(model: "claude-opus-4-8", effort: "xhigh", fast: true)
        XCTAssertTrue(claudeFast.enumerated().contains { $0.element == "--effort" && claudeFast.indices.contains($0.offset + 1) && claudeFast[$0.offset + 1] == "xhigh" })
        XCTAssertTrue(claudeFast.enumerated().contains { $0.element == "--settings" && claudeFast.indices.contains($0.offset + 1) && claudeFast[$0.offset + 1] == #"{"fastMode":true}"# })
        XCTAssertTrue(claudeFast.contains("--no-session-persistence"))

        let good = Data("""
            {"type":"thread.started"}
            {"type":"item.completed","item":{"type":"agent_message","text":"Відповідь"}}
            {"type":"turn.completed"}
            """.utf8)
        XCTAssertEqual(try ModelChannels.parseCodexReply(good, expectedModel: "gpt-6-luna"), "Відповідь")
        let wrongModel = Data("""
            {"type":"thread.started","model":"gpt-6-sol"}
            {"type":"item.completed","item":{"type":"agent_message","text":"Відповідь"}}
            {"type":"turn.completed"}
            """.utf8)
        XCTAssertThrowsError(try ModelChannels.parseCodexReply(wrongModel, expectedModel: "gpt-6-luna"))
        let toolCall = Data("""
            {"type":"item.completed","item":{"type":"command_execution"}}
            {"type":"turn.completed"}
            """.utf8)
        XCTAssertThrowsError(try ModelChannels.parseCodexReply(toolCall))
    }

    func testCancelledCommandThatIgnoresTermIsKilledPromptly() async throws {
        let started = Date()
        let task = Task {
            try await ModelChannels.run(URL(fileURLWithPath: "/bin/sh"), args: ["-c", "trap '' TERM; while :; do :; done"], timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Stubborn command must not survive cancellation")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        }
    }

    func testLiveInstalledChannelsWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_CLI"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_CLI=1 to check installed, authenticated clients")
        }
        let inventory = await ModelChannels.discover(localModels: ["gemma4:12b-it-qat"])
        XCTAssertTrue(inventory.choices.contains { $0.channel == .ollama && $0.model == "gemma4:12b-it-qat" })
        let claudeAlias = try XCTUnwrap(inventory.choices.first { $0.channel == .claude && $0.model == "sonnet" }, inventory.claudeStatus)
        XCTAssertNil(claudeAlias.effectiveModel)
        XCTAssertTrue(claudeAlias.capabilities.reasoningEfforts.isEmpty)
        XCTAssertFalse(claudeAlias.capabilities.supportsFast)
        let codexChoice = try XCTUnwrap(inventory.choices.first { $0.channel == .codex && $0.model == "gpt-6-sol" }, inventory.codexStatus)
        XCTAssertFalse(codexChoice.capabilities.reasoningEfforts.isEmpty, inventory.codexStatus)
    }

    func testLiveManualRepliesWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_REPLY"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_REPLY=1 to send synthetic manual prompts through both CLIs")
        }
        let choices = [
            ModelChoice(channel: .claude, model: "haiku", title: "Claude Haiku"),
            ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        ]
        for choice in choices {
            let answer = try await ModelChannels.generateReply(
                using: choice,
                before: "Дякую за повідомлення. ", after: "",
                context: "Колега запитав, чи можна обговорити план завтра о 10:00.",
                sources: [], style: .short
            )
            XCTAssertFalse(answer.isEmpty, choice.title)
            XCTAssertLessThanOrEqual(answer.count, 2500, choice.title)
        }
    }

    func testLiveTaskTextWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_TASK_TEXT"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_TASK_TEXT=1 for one synthetic standard-speed task-text request")
        }
        let inventory = await ModelChannels.discover(localModels: [])
        let choice: ModelChoice
        if let codex = inventory.choices.first(where: { $0.channel == .codex && $0.effectiveModel != nil }) {
            choice = codex
        } else if let claude = inventory.choices.first(where: { $0.channel == .claude }) {
            let effectiveModel = try await ModelChannels.probeClaudeModel(alias: claude.model)
            choice = try ModelChannels.confirmedClaudeChoice(alias: claude.model, effectiveModel: effectiveModel)
        } else {
            throw XCTSkip("No authenticated Codex or Claude channel is available")
        }

        let expected = "tinybrain-task-text-ready"
        let answer = try await ModelChannels.generateTaskText(
            using: choice,
            system: "Reply with exactly the requested token and no punctuation.",
            prompt: "Return exactly: \(expected)",
            json: false,
            maximumOutputCharacters: 80
        )
        print("TINYBRAIN_TASK_TEXT_PROBE channel=\(choice.channel.rawValue) effectiveModel=\(choice.effectiveModel ?? choice.model) output=\(answer)")
        XCTAssertEqual(answer, expected)
    }

    func testLiveExplicitShortSuggestionsWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_SHORT"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_SHORT=1 for synthetic non-Fast short suggestions")
        }
        let choices = [
            ModelChoice(channel: .claude, model: "haiku", title: "Claude Haiku"),
            ModelChoice(channel: .codex, model: "gpt-6-luna", title: "GPT-6 Luna")
        ]
        let requestedChannel = ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_SHORT_CHANNEL"]
        let selectedChoices = requestedChannel.map { channel in
            choices.filter { $0.channel.rawValue.caseInsensitiveCompare(channel) == .orderedSame }
        } ?? choices
        guard !selectedChoices.isEmpty else {
            throw XCTSkip("TINYBRAIN_PROBE_SHORT_CHANNEL must match an available channel such as codex")
        }
        for choice in selectedChoices {
            for sample in ["first", "second"] {
                let startedAt = ProcessInfo.processInfo.systemUptime
                let suggestion = try await ModelChannels.generate(
                    action: .complete, using: choice, before: "Сьогодні ми ", after: "",
                    context: "Синтетична зустріч про план.", sources: [], style: .short
                )
                let elapsedMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
                print(
                    "TINYBRAIN_MODEL_ROUTE_E2E channel=\(choice.channel.rawValue) " +
                    "requested_model=\(choice.model) sample=\(sample) " +
                    "elapsed_ms=\(elapsedMilliseconds)"
                )
                XCTAssertFalse(suggestion.isEmpty, choice.title)
                XCTAssertLessThanOrEqual(suggestion.split(whereSeparator: \.isWhitespace).count, 8, choice.title)
            }
        }
    }

    func testLiveStrongLocalReplyWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["TINYBRAIN_PROBE_LOCAL_REPLY"] == "1" else {
            throw XCTSkip("Run with TINYBRAIN_PROBE_LOCAL_REPLY=1 to test installed Gemma 12B")
        }
        let answer = try await ModelChannels.generateReply(
            using: ModelChoice(channel: .ollama, model: "gemma4:12b-it-qat", title: "Gemma 12B"),
            before: "Дякую за повідомлення. ", after: "",
            context: "Колега запитав, чи підходить синтетична зустріч завтра о 10:00.",
            sources: [], style: .short
        )
        XCTAssertFalse(answer.isEmpty)
        XCTAssertLessThanOrEqual(answer.count, 2500)
    }

    func testCompletionMarkerNeedsItsWholeLine() {
        let marker = Data(#""type":"turn.completed""#.utf8)
        let partial = Data(#"{"type":"item.completed"}\#n{"type":"turn.completed","usage":{"#.utf8)
        let whole = Data(#"{"type":"item.completed"}\#n{"type":"turn.completed","usage":{}}\#n"#.utf8)
        XCTAssertFalse(ModelChannels.containsCompleteLine(partial, marker: marker))
        XCTAssertTrue(ModelChannels.containsCompleteLine(whole, marker: marker))
        XCTAssertFalse(ModelChannels.containsCompleteLine(Data(), marker: marker))
    }
}
