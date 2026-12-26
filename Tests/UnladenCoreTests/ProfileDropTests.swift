import Testing
@_spi(Wire) import UnladenCore

/// Parameters a Profile declares unsupported are removed by the transform
/// with an `unsupported_by_model` warning, once; the codec does not report
/// them again.
@Suite struct ProfileDropTests {
    private func prepared(
        _ reference: String, preferring: APIProtocol? = nil, stream: Bool = false, _ edit: (inout WireRequest) -> Void,
    ) throws -> UpstreamRequest {
        var request = WireRequest(model: "x", messages: [WireMessage(role: .user, parts: [.text(WireText("Hi"))])])
        edit(&request)
        let target = try ProviderRegistry.builtIn.resolve(reference, preferring: preferring)
        return try UpstreamCall(target: target, apiKey: "k", transport: MockTransport { _, _ in throw CancellationError() })
            .prepare(request, stream: stream)
    }

    @Test func anthropicDeclaresWhatItHasNoFieldFor() throws {
        let prepared = try prepared("anthropic/claude-sonnet-5") {
            $0.seed = 7
            $0.frequencyPenalty = 0.1
            $0.presencePenalty = 0.1
            $0.responseFormat = WireResponseFormat(kind: .jsonObject)
            $0.temperature = 0.5
        }
        let paths = prepared.warnings.map(\.path).sorted()
        #expect(paths == ["frequency_penalty", "presence_penalty", "response_format", "seed", "temperature"], "\(prepared.warnings)")
        #expect(prepared.warnings.allSatisfy { $0.code == .unsupportedByModel && !$0.isEscalatedWhenStrict })
    }

    @Test func geminiDeclaresUserAndSerialToolCalls() throws {
        let prepared = try prepared("gemini/gemini-2.5-flash") {
            $0.user = "u"
            $0.parallelToolCalls = false
        }
        #expect(prepared.warnings.map(\.path).sorted() == ["parallel_tool_calls", "user"], "\(prepared.warnings)")
        #expect(prepared.warnings.allSatisfy { $0.code == .unsupportedByModel })
    }

    @Test func chatAndResponsesDeclareTheirGaps() throws {
        let chat = try prepared("deepseek/deepseek-chat") { $0.topK = 40 }
        #expect(chat.warnings.map(\.code) == [.unsupportedByModel])
        let responses = try prepared("openai/gpt-4.1") {
            $0.seed = 1
            $0.stop = .multiple(["x"])
        }
        #expect(responses.warnings.map(\.path).sorted() == ["seed", "stop"])
        #expect(responses.warnings.allSatisfy { $0.code == .unsupportedByModel })
    }

    @Test func glmTakesAnEffortFrom5_2On() throws {
        func sent(_ model: String, _ api: APIProtocol, _ reasoning: WireReasoningConfig) throws -> (effort: JSONValue?, thinking: JSONValue?) {
            let body = try JSONValue(parsing: try prepared("zai/" + model, preferring: api) { $0.reasoning = reasoning }.body)
            return (api == .chatCompletions ? body["reasoning_effort"] : body["output_config"]?["effort"], body["thinking"])
        }
        for model in ["glm-5.3", "glm-5.3-flash"] {
            #expect(try sent(model, .chatCompletions, WireReasoningConfig(effort: "medium")).effort == "high")
            #expect(try sent(model, .chatCompletions, WireReasoningConfig(effort: "xhigh")).effort == "max")
            #expect(try sent(model, .chatCompletions, WireReasoningConfig(effort: "none")).effort == "low")
            #expect(try sent(model, .anthropicMessages, WireReasoningConfig(enabled: false)) == ("low", nil))
        }
        #expect(try sent("glm-5.3", .anthropicMessages, WireReasoningConfig(effort: "max", enabled: true)) == ("max", ["type": "adaptive"]))
        #expect(try sent("glm-5.2", .chatCompletions, WireReasoningConfig(effort: "medium")).effort == "medium")
        #expect(try sent("glm-5.2", .anthropicMessages, WireReasoningConfig(enabled: false)).thinking == ["type": "disabled"])
        #expect(try sent("glm-5.1", .chatCompletions, WireReasoningConfig(effort: "high")).effort == nil)
        #expect(try ProviderRegistry.builtIn.resolve("zai/glm-5.3").profile.chatToolStream == true)
    }

    @Test func kimiK3IsSentNoSampling() throws {
        for api in [APIProtocol.chatCompletions, .anthropicMessages] {
            let prepared = try prepared("moonshot/kimi-k3", preferring: api) {
                $0.temperature = 0.3
                $0.topP = 0.5
            }
            let body = try JSONValue(parsing: prepared.body)
            #expect(body["temperature"] == nil && body["top_p"] == nil)
            #expect(prepared.warnings.map(\.path).sorted() == ["temperature", "top_p"])
        }
    }

    @Test func claudeThatCannotStopThinkingIsNotAskedTo() throws {
        func thinking(_ reference: String, _ reasoning: WireReasoningConfig) throws -> (JSONValue?, JSONValue?) {
            let body = try JSONValue(parsing: try prepared(reference) { $0.reasoning = reasoning }.body)
            return (body["thinking"], body["output_config"]?["effort"])
        }
        #expect(try thinking("anthropic/claude-fable-5-2", WireReasoningConfig(enabled: false)) == (nil, "low"))
        #expect(try thinking("anthropic/claude-opus-5-5", WireReasoningConfig(effort: "none")) == (nil, "low"))
        #expect(try thinking("anthropic/claude-opus-5-6", WireReasoningConfig(effort: "high", enabled: false)) == (nil, "high"))
        #expect(try thinking("anthropic/claude-sonnet-5-6", WireReasoningConfig(enabled: false)) == (nil, "low"))
        #expect(try thinking("anthropic/claude-opus-5", WireReasoningConfig(effort: "max", enabled: false)) == (nil, "max"))
        #expect(try thinking("anthropic/claude-opus-5", WireReasoningConfig(effort: "high", enabled: false)) == (["type": "disabled"], "high"))
        #expect(try thinking("anthropic/claude-sonnet-5", WireReasoningConfig(enabled: false)).0 == ["type": "disabled"])
    }

    @Test func claudeThatCannotBeMadeToCallAToolIsLeftToChoose() throws {
        func choice(_ model: String, _ choice: WireToolChoice) throws -> (JSONValue?, [WireWarning.Code]) {
            let prepared = try prepared("anthropic/" + model) {
                $0.tools = [.function(WireFunctionTool(name: "f"))]
                $0.toolChoice = choice
            }
            return (try JSONValue(parsing: prepared.body)["tool_choice"], prepared.warnings.map(\.code))
        }
        for model in ["claude-opus-5-5", "claude-opus-5-6", "claude-sonnet-5-5", "claude-sonnet-5-6", "claude-fable-5-1", "claude-fable-5-2"] {
            #expect(try choice(model, .required) == (["type": "auto"], [.unsupportedByModel]), "\(model)")
            #expect(try choice(model, .function("f")) == (["type": "auto"], [.unsupportedByModel]), "\(model)")
            #expect(try choice(model, .none) == (["type": "none"], []), "\(model)")
        }
        for model in ["claude-opus-5", "claude-sonnet-5", "claude-haiku-5-5", "claude-fable-5"] {
            #expect(try choice(model, .required) == (["type": "any"], []), "\(model)")
        }
    }

    @Test func currentClaudeIsAskedForAThinkingSummaryByOtherProtocols() throws {
        func thinking(_ reference: String, source: WireProtocol?, visible: Bool? = nil) throws -> JSONValue? {
            try JSONValue(parsing: try prepared(reference) {
                $0.source = source
                $0.reasoning = WireReasoningConfig(enabled: true, visible: visible)
            }.body)["thinking"]
        }
        #expect(try thinking("anthropic/claude-opus-5-5", source: .chatCompletions) == ["type": "adaptive", "display": "summarized"])
        #expect(try thinking("anthropic/claude-opus-5-5", source: .gemini, visible: false) == ["type": "adaptive", "display": "omitted"])
        #expect(try thinking("anthropic/claude-opus-5-5", source: .anthropicMessages) == ["type": "adaptive"])
        #expect(try thinking("anthropic/claude-sonnet-4-6", source: .chatCompletions) == ["type": "adaptive"])
    }

    @Test func claudeFourFiveTakesATemperatureOrATopP() throws {
        func sampling(_ reference: String) throws -> (JSONValue?, JSONValue?) {
            let body = try JSONValue(parsing: try prepared(reference) {
                $0.temperature = 0.5
                $0.topP = 0.9
            }.body)
            return (body["temperature"], body["top_p"])
        }
        #expect(try sampling("anthropic/claude-sonnet-4-5") == (0.5, nil))
        #expect(try sampling("anthropic/claude-opus-4-6") == (0.5, nil))
        #expect(try sampling("anthropic/claude-sonnet-4-0") == (0.5, 0.9))
    }

    @Test func xAIGetsARequiredArrayOnEveryObjectSchema() throws {
        let schema: JSONValue = [
            "type": "object",
            "properties": [
                "where": ["type": ["object", "null"], "properties": ["path": ["type": "string"]]],
                "named": ["type": "object", "properties": [:], "required": ["x"]],
                "list": ["type": "array", "items": ["type": "object", "properties": [:]]],
                "plain": ["type": "string", "required": .null, "default": ["type": "object"]],
            ],
            "additionalProperties": false,
        ]
        for wire in [APIProtocol.responses, .chatCompletions] {
            let body = try JSONValue(parsing: try prepared("xai/grok-4.5", preferring: wire) {
                $0.tools = [.function(WireFunctionTool(name: "read", parameters: schema)), .function(WireFunctionTool(name: "list"))]
            }.body)
            let tool = try #require(body["tools"]?[0])
            let sent = try #require(tool["parameters"] ?? tool["function"]?["parameters"])
            #expect(sent["required"] == [])
            #expect(sent["properties"]?["where"]?["required"] == [])
            #expect(sent["properties"]?["named"]?["required"] == ["x"])
            #expect(sent["properties"]?["list"]?["items"]?["required"] == [])
            #expect(sent["properties"]?["plain"] == ["type": "string", "default": ["type": "object"]])
        }
    }

    @Test func glmIsAskedToStreamAToolCallsArguments() throws {
        func body(_ reference: String, stream: Bool = true, tools: Bool = true) throws -> JSONValue {
            try JSONValue(parsing: try prepared(reference, preferring: .chatCompletions, stream: stream) {
                if tools { $0.tools = [.function(WireFunctionTool(name: "read", parameters: ["type": "object"]))] }
            }.body)
        }
        #expect(try body("zai/glm-5.1")["tool_stream"] == true)
        #expect(try body("zhipu-coding/glm-4.6")["tool_stream"] == true)
        #expect(try body("zai/glm-5-turbo")["tool_stream"] == nil)
        #expect(try body("zai/glm-4.7-flash")["tool_stream"] == nil)
        #expect(try body("zai/glm-5.1", stream: false)["tool_stream"] == nil)
        #expect(try body("zai/glm-5.1", tools: false)["tool_stream"] == nil)
    }

    @Test func instructionsGoInTheInputWhereTheyAreKeptOutOfTheCache() throws {
        func body(_ reference: String, previous: Bool = false) throws -> JSONValue {
            try JSONValue(parsing: try prepared(reference) {
                $0.instructions = [.text(WireText("Be brief."))]
                if previous { $0.extra["previous_response_id"] = "resp_1" }
            }.body)
        }
        let moved = try body("openai/gpt-6.2-sol")
        #expect(moved["instructions"] == nil)
        #expect(moved["input"]?[0]?["role"] == "developer")
        #expect(moved["input"]?.arrayValue?.count == 2)
        #expect(try body("openai/gpt-6.1-terra")["instructions"] == "Be brief.")
        #expect(try body("openai/gpt-6.3-astra", previous: true)["instructions"] == "Be brief.")
    }

    @Test func noReasoningAndUncontrolledReasoningAreDeclared() throws {
        for reference in ["moonshot/kimi-k2-0905-preview", "xai/grok-4", "openai/gpt-5-chat-latest"] {
            let prepared = try prepared(reference) { $0.reasoning = WireReasoningConfig(effort: "high") }
            #expect(prepared.warnings.map(\.code) == [.unsupportedByModel], "\(reference): \(prepared.warnings)")
        }
    }

    /// Images are content, not a parameter: still a lossy drop.
    @Test func imagesStayLossy() {
        var request = WireRequest(model: "x", messages: [WireMessage(role: .user, parts: [
            .text(WireText("What?")), .image(WireMedia(source: .url("https://example.com/a.png"))),
        ])])
        var warnings: [WireWarning] = []
        WireTransforms.dropUnsupportedParams(&request, profile: Profile(supportsImages: false), warnings: &warnings)
        #expect(warnings.map(\.code) == [.droppedContent])
        #expect(warnings.allSatisfy { $0.isEscalatedWhenStrict })
    }

    /// Endpoint declarations (protocol gaps) and a model rule's add up.
    @Test func unsupportedParametersAccumulateAcrossMerges() throws {
        let profile = try ProviderRegistry.builtIn.resolve("anthropic/claude-sonnet-5").profile
        let declared = profile.unsupportedParameters ?? []
        #expect(declared.isSuperset(of: [.temperature, .topP, .topK, .seed, .frequencyPenalty, .presencePenalty, .responseFormat]))
    }
}
