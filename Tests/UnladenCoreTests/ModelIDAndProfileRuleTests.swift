import HTTPTypes
import Testing
@_spi(Wire) import UnladenCore

/// Whether `body` throws ``ModelReferenceError/invalidModelID(_:reason:)``.
private func rejectsModelID(_ body: () throws(ModelReferenceError) -> ResolvedModel) -> Bool {
    do {
        _ = try body()
        return false
    } catch {
        if case .invalidModelID = error { return true }
        return false
    }
}

/// Model ids are validated when a reference is resolved: nothing that can
/// leave the model's place in an upstream URL gets through.
@Suite struct ModelIDValidationTests {
    let registry = ProviderRegistry.builtIn

    @Test(arguments: [
        "gemini/../../v1beta/cachedContents?key=EVIL#",
        "gemini/gemini-2.5-flash?alt=json",
        "gemini/gemini-2.5-flash#x",
        "gemini/a/b",
        "openai/gpt-4o\r\nX-Injected: 1",
        "openai/gpt 4o",
        "openai/gpt-4o\t",
        "openai/..",
        "openai/../gpt-4o",
        "openai/gpt-4o/..",
        "openai/./gpt-4o",
        "openai/gpt\\4o",
        "openai/gpt-4o\u{7F}",
        "openrouter/anthropic//claude-sonnet-4-5",
        "openrouter/anthropic/claude-sonnet-4-5?x=1",
    ])
    func rejected(_ reference: String) {
        #expect(rejectsModelID { () throws(ModelReferenceError) in try registry.resolve(reference) }, "\(reference)")
    }

    @Test(arguments: [
        "openai/gpt-4o",
        "openai/gpt-5.2",
        "openrouter/anthropic/claude-sonnet-4-5",
        "openrouter/meta-llama/llama-3.3-70b-instruct:free",
        "gemini/gemini-2.5-flash",
        "gemini/models/gemini-2.5-flash",
        "together/meta-llama/Llama-3.3-70B-Instruct-Turbo",
        "ollama/llama3.2:latest",
    ])
    func accepted(_ reference: String) throws {
        _ = try registry.resolve(reference)
    }

    @Test func providerResolveValidatesToo() {
        let gemini = Presets.gemini
        #expect(rejectsModelID { () throws(ModelReferenceError) in try gemini.resolve(model: "../cachedContents") })
    }
}

@Suite struct GeminiPathEncodingTests {
    @Test func modelSegmentIsPercentEncoded() {
        #expect(GeminiCodec.path(model: "gemini-2.5-flash", stream: false) == "/v1beta/models/gemini-2.5-flash:generateContent")
        #expect(GeminiCodec.path(model: "models/gemini-2.5-flash", stream: true) == "/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        let evil = GeminiCodec.path(model: "../../v1beta/cachedContents?key=EVIL#", stream: false)
        #expect(evil == "/v1beta/models/..%2F..%2Fv1beta%2FcachedContents%3Fkey%3DEVIL%23:generateContent")
        #expect(!evil.contains("?") && !evil.contains("#"))
    }

    /// A hand-built ``ResolvedModel`` skips reference validation; the
    /// request path is still safe.
    @Test func handBuiltTargetCannotEscapeTheModelSegment() throws {
        let target = ResolvedModel(
            provider: "gemini", model: "../../v1beta/cachedContents?key=EVIL#",
            endpoint: Presets.gemini.endpoints[0], profile: Profile(),
        )
        let call = UpstreamCall(target: target, apiKey: "k", transport: MockTransport { _, _ in throw CancellationError() })
        let prepared = try call.prepare(
            WireRequest(model: "x", messages: [WireMessage(role: .user, parts: [.text(WireText("Hi"))])]), stream: false,
        )
        let path = try #require(prepared.http.path)
        #expect(path.hasPrefix("/v1beta/models/"))
        #expect(!path.contains("?") && !path.contains("#") && !path.contains("/../"))
    }
}

@Suite struct StrictClassificationTests {
    @Test func losslessCodesAreNotEscalated() {
        #expect(!WireWarning(.unknownField, "kept unknown field `x`", path: "x").isEscalatedWhenStrict)
        #expect(!WireWarning(.opaqueContent, "kept as opaque", path: "input[0]").isEscalatedWhenStrict)
        #expect(!WireWarning(.adjusted, "lowered", path: "max_tokens").isEscalatedWhenStrict)
        #expect(!WireWarning(.droppedField, "cache hint", path: "prompt_cache_key").isEscalatedWhenStrict)
        #expect(!WireWarning(.droppedContent, "cache hint", path: "messages[0].content[0].cache_control").isEscalatedWhenStrict)
    }

    @Test func lossyCodesAreEscalated() {
        #expect(WireWarning(.droppedField, "dropped", path: "logit_bias").isEscalatedWhenStrict)
        #expect(WireWarning(.droppedContent, "dropped", path: "messages[0]").isEscalatedWhenStrict)
        #expect(WireWarning(.lossyConversion, "joined", path: "system").isEscalatedWhenStrict)
        #expect(WireWarning(.unsupportedValue, "ignored", path: "x").isEscalatedWhenStrict)
    }
}

/// An effort that fully expresses the request goes to Chat without a
/// warning, however the effort was arrived at.
@Suite struct ChatEffortWarningTests {
    private func encode(_ reasoning: WireReasoningConfig) -> WireEncoded {
        var request = WireRequest(model: "gpt-5", messages: [WireMessage(role: .user, parts: [.text(WireText("Hi"))])])
        request.reasoning = reasoning
        return ChatCompletionsCodec.buildRequest(request)
    }

    @Test func budgetConvertedToEffortIsNotAWarning() throws {
        let profile = try ProviderRegistry.builtIn.resolve("openai/gpt-5", preferring: .chatCompletions).profile
        for enabled in [true, nil] as [Bool?] {
            var request = WireRequest(model: "gpt-5", messages: [WireMessage(role: .user, parts: [.text(WireText("Hi"))])])
            request.reasoning = WireReasoningConfig(budgetTokens: 4096, enabled: enabled)
            var warnings: [WireWarning] = []
            WireTransforms.mapReasoningEffort(&request, profile: profile, warnings: &warnings)
            #expect(warnings.allSatisfy { $0.code == .adjusted })
            let encoded = ChatCompletionsCodec.buildRequest(request)
            #expect(encoded.warnings == [])
            #expect((try JSONValue(parsing: encoded.body))["reasoning_effort"]?.stringValue != nil)
        }
    }

    @Test func whatEffortCannotSayIsStillAWarning() {
        #expect(encode(WireReasoningConfig(effort: "low", enabled: true)).warnings == [])
        #expect(encode(WireReasoningConfig(effort: "none", enabled: false)).warnings == [])
        #expect(!encode(WireReasoningConfig(enabled: true)).warnings.isEmpty)
        #expect(!encode(WireReasoningConfig(enabled: false)).warnings.isEmpty)
        #expect(!encode(WireReasoningConfig(effort: "low", enabled: false)).warnings.isEmpty)
        #expect(!encode(WireReasoningConfig(effort: "low", budgetTokens: 100)).warnings.isEmpty)
        #expect(!encode(WireReasoningConfig(effort: "low", visible: false)).warnings.isEmpty)
    }
}

@Suite struct MistralToolIDTests {
    private func isMistralID(_ id: String) -> Bool {
        id.utf8.count == 9 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private func ids(_ request: WireRequest) -> (calls: [String], results: [String]) {
        var calls: [String] = [], results: [String] = []
        for message in request.messages {
            for part in message.parts {
                switch part {
                case .toolCall(let call): calls.append(call.id)
                case .toolResult(let result): results.append(result.callID)
                default: break
                }
            }
        }
        return (calls, results)
    }

    private func conversation(_ callIDs: [String]) -> WireRequest {
        WireRequest(model: "m", messages: [
            WireMessage(role: .user, parts: [.text(WireText("Weather?"))]),
            WireMessage(role: .assistant, parts: callIDs.map { .toolCall(WireToolCall(id: $0, name: "get_weather", arguments: "{}")) }),
        ] + callIDs.map { WireMessage(role: .tool, parts: [.toolResult(WireToolResult(callID: $0, content: [.text(WireText("18"))]))]) },
        source: .chatCompletions)
    }

    @Test func foreignIDsAreRewrittenConsistently() {
        let foreign = ["toolu_01A09q90qw90lq917835lq9", "call_abc123def456", "fc_1", "abcDEF123"]
        var request = conversation(foreign)
        WireTransforms.mistralToolIDs(&request)
        let (calls, results) = ids(request)
        #expect(calls.count == 4 && calls.allSatisfy(isMistralID))
        #expect(calls == results)
        #expect(Set(calls).count == 4)
        // Already valid: unchanged.
        #expect(calls[3] == "abcDEF123")
        // Deterministic.
        var again = conversation(foreign)
        WireTransforms.mistralToolIDs(&again)
        #expect(ids(again).calls == calls)
    }

    @Test func collisionsAreResolvedDeterministically() {
        // A valid id equal to what a foreign id would be rewritten to.
        var probe = conversation(["toolu_x"])
        WireTransforms.mistralToolIDs(&probe)
        let taken = ids(probe).calls[0]
        var request = conversation(["toolu_x", taken])
        WireTransforms.mistralToolIDs(&request)
        let (calls, results) = ids(request)
        #expect(calls[1] == taken)
        #expect(calls[0] != taken && isMistralID(calls[0]))
        #expect(calls == results)
    }

    @Test func mistralPresetUsesIt() throws {
        let target = try ProviderRegistry.builtIn.resolve("mistral/mistral-small-latest")
        #expect(target.profile.transforms?.contains(.mistralToolIDs) == true)
    }
}

@Suite struct GPT5ChatRuleTests {
    @Test func gpt5ChatLatestKeepsTemperature() throws {
        for reference in ["openai/gpt-5-chat-latest", "openrouter/openai/gpt-5-chat"] {
            let profile = try ProviderRegistry.builtIn.resolve(reference).profile
            #expect(profile.unsupportedParameters?.contains(.temperature) != true, "\(reference)")
            #expect(profile.supportsReasoning == false, "\(reference)")
        }
        let gpt5 = try ProviderRegistry.builtIn.resolve("openai/gpt-5-mini").profile
        #expect(gpt5.unsupportedParameters?.contains(.temperature) == true)
    }
}

@Suite struct GenerationRuleTests {
    @Test func generationMatchesANumberAtLeastItsFloor() {
        let rule = ModelRule(.generation("gemini-", from: 3), Profile(supportsTools: true))
        let provider = Provider(id: "p", endpoints: [], models: [rule])
        for model in ["gemini-3-pro-preview", "Gemini-4-flash", "gemini-10"] {
            #expect(provider.rule(for: model) == rule, "\(model)")
        }
        for model in ["gemini-2.5-pro", "gemini-exp-1206", "gemini-"] {
            #expect(provider.rule(for: model) == nil, "\(model)")
        }
    }

    @Test func laterGeminiGenerationsTakeAThinkingLevel() throws {
        for reference in ["gemini/gemini-3-flash", "gemini/gemini-4-pro", "antigravity/gemini-4-flash"] {
            let profile = try ProviderRegistry.builtIn.resolve(reference).profile
            #expect(profile.reasoningControl == .thinkingLevel, "\(reference)")
        }
        #expect(try ProviderRegistry.builtIn.resolve("gemini/gemini-2.5-pro").profile.reasoningControl == .budget)
        // The longer prefix still wins over a generation.
        #expect(try ProviderRegistry.builtIn.resolve("gemini/gemini-3-pro-preview").profile.effortLevels == ["low", "medium", "high"])
    }

    @Test func geminiThinkingLevelsByModel() throws {
        func levels(_ model: String) throws -> [String]? { try ProviderRegistry.builtIn.resolve("gemini/" + model).profile.effortLevels }
        #expect(try levels("gemini-3-flash-preview") == ["minimal", "low", "medium", "high"])
        #expect(try levels("gemini-3.5-flash") == ["minimal", "low", "medium", "high"])
        #expect(try levels("gemini-3.1-pro-preview") == ["low", "medium", "high"])
        #expect(try levels("gemini-3.8-flash") == ["low", "medium", "high"])
        #expect(try levels("gemini-4-carbon") == ["low", "medium", "high"])
        #expect(try levels("gemini-4-neon") == ["low", "medium", "high", "xhigh"])
        #expect(try levels("gemini-flash-latest") == ["low", "medium", "high"])
        #expect(try ProviderRegistry.builtIn.resolve("gemini/gemini-pro-latest").profile.reasoningControl == .thinkingLevel)
    }

    @Test func geminiHeliumTakesAThinkingLevel() throws {
        // Antigravity's, under its own name, stops at `high`.
        for (reference, most) in [("gemini/gemini-helium", "XHIGH"), ("antigravity/gemini-4-helium", "HIGH")] {
            let target = try ProviderRegistry.builtIn.resolve(reference)
            var request = WireRequest(model: "x", messages: [WireMessage(role: .user, parts: [.text(WireText("Hi"))])])
            for (asked, sent) in [("xhigh", most), ("medium", "MEDIUM"), ("none", "MINIMAL")] {
                request.reasoning = WireReasoningConfig(effort: asked)
                let prepared = try UpstreamCall(target: target, apiKey: "k", transport: MockTransport { _, _ in throw CancellationError() })
                    .prepare(request, stream: false)
                let config = try JSONValue(parsing: prepared.body)["generationConfig"]?["thinkingConfig"]
                #expect(config?["thinkingLevel"]?.stringValue?.uppercased() == sent, "\(reference) \(asked)")
                #expect(config?["thinkingBudget"] == nil)
            }
        }
    }

    @Test func grokEffortByModel() throws {
        func profile(_ model: String) throws -> Profile { try ProviderRegistry.builtIn.resolve("xai/" + model).profile }
        #expect(try profile("grok-4").reasoningControl == .uncontrolled)
        #expect(try profile("grok-4.20-reasoning").reasoningControl == .uncontrolled)
        let chat = try Presets.xAI.resolve(model: "grok-4.20-non-reasoning", preferring: .chatCompletions).profile
        #expect(chat.unsupportedParameters?.contains(.stop) == false)
        #expect(try Presets.xAI.resolve(model: "grok-3", preferring: .chatCompletions).profile.unsupportedParameters?.contains(.stop) == true)
        #expect(try profile("grok-4.7").effortLevels == ["low", "medium", "high", "xhigh"])
        #expect(try profile("grok-5").effortLevels == ["low", "medium", "high", "xhigh"])
        #expect(try profile("grok-3").unsupportedParameters?.contains(.presencePenalty) == true)
    }

    @Test func laterGPTGenerationsReason() throws {
        func levels(_ reference: String) throws -> [String]? { try ProviderRegistry.builtIn.resolve(reference).profile.effortLevels }
        let fiveTwo = ["none", "low", "medium", "high", "xhigh"]
        for reference in ["openai/gpt-5.2", "openai/gpt-5.4-mini", "openai/gpt-6", "openrouter/openai/gpt-7-pro"] {
            let profile = try ProviderRegistry.builtIn.resolve(reference).profile
            #expect(profile.reasoningControl == .effort, "\(reference)")
            #expect(profile.unsupportedParameters?.contains(.temperature) == true, "\(reference)")
        }
        #expect(try levels("openai/gpt-5.1") == ["none", "low", "medium", "high"])
        #expect(try levels("openai/gpt-5.2") == fiveTwo)
        #expect(try levels("openai/gpt-5.5") == fiveTwo)
        #expect(try levels("openai/gpt-5.6-sol") == fiveTwo + ["max"])
        #expect(try levels("openai/gpt-6-luna") == fiveTwo + ["max"])
        #expect(try levels("openai/gpt-6.1-terra") == fiveTwo + ["max"])
        // No `none`: these cannot stop reasoning.
        for model in ["gpt-6-astra", "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.3-astra"] {
            #expect(try levels("openai/" + model) == ["low", "medium", "high", "xhigh", "max"], "\(model)")
        }
        #expect(try levels("openai/gpt-5.4-pro") == ["medium", "high", "xhigh"])
        #expect(try levels("openai/gpt-5-pro") == ["high"])
        #expect(try levels("openai/gpt-5.2-chat-latest") == ["medium"])
        #expect(try ProviderRegistry.builtIn.resolve("openai/gpt-4o").profile.reasoningControl == nil)
    }
}
