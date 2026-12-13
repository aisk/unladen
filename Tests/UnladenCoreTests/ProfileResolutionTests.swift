import Testing
@_spi(Wire) import UnladenCore

@Suite struct ProfileResolutionTests {
    static let chat = Endpoint(
        system: "lab", apiProtocol: .chatCompletions, baseURL: "https://lab.example/v1",
        defaults: Profile(defaultMaxOutputTokens: 1000, supportsTools: true, transforms: [.pairToolCalls]),
    )
    static let messages = Endpoint(system: "lab", apiProtocol: .anthropicMessages, baseURL: "https://lab.example")

    @Test func exactBeatsLongestPrefixBeatsPattern() throws {
        let provider = Provider(id: "lab", endpoints: [Self.chat], models: [
            ModelRule(.pattern("m-*"), Profile(maxOutputTokens: 1)),
            ModelRule(.prefix("m-"), Profile(maxOutputTokens: 2)),
            ModelRule(.prefix("m-large"), Profile(maxOutputTokens: 3)),
            ModelRule(.exact("m-large-2"), Profile(maxOutputTokens: 4)),
            ModelRule(.pattern("x-*-mini"), Profile(maxOutputTokens: 5)),
            ModelRule(.pattern("x-*"), Profile(maxOutputTokens: 6)),
        ])
        #expect(provider.rule(for: "m-large-2")?.profile.maxOutputTokens == 4)
        #expect(provider.rule(for: "M-LARGE-2")?.profile.maxOutputTokens == 4)
        #expect(provider.rule(for: "m-large-3")?.profile.maxOutputTokens == 3)
        #expect(provider.rule(for: "m-small")?.profile.maxOutputTokens == 2)
        // Patterns: first match in declaration order.
        #expect(provider.rule(for: "x-a-mini")?.profile.maxOutputTokens == 5)
        #expect(provider.rule(for: "x-a-max")?.profile.maxOutputTokens == 6)
        #expect(provider.rule(for: "other") == nil)
    }

    @Test func modelRuleMergesOverEndpointDefaults() throws {
        let provider = Provider(id: "lab", endpoints: [Self.chat], models: [
            ModelRule(.prefix("m-"), Profile(defaultMaxOutputTokens: 2000, supportsTools: false)),
        ])
        let resolved = try provider.resolve(model: "m-1")
        #expect(resolved.profile.defaultMaxOutputTokens == 2000)
        #expect(resolved.profile.supportsTools == false)
        // Unset in the rule: the endpoint's value stands.
        #expect(resolved.profile.transforms == [.pairToolCalls])
        // No rule: endpoint defaults alone.
        #expect(try provider.resolve(model: "z").profile == Self.chat.defaults)
    }

    @Test func endpointChoice() throws {
        let provider = Provider(id: "lab", endpoints: [Self.chat, Self.messages], models: [
            ModelRule(.prefix("claude-"), Profile(forcedProtocol: .anthropicMessages)),
            ModelRule(.prefix("gemini-"), Profile(forcedProtocol: .gemini)),
        ])
        #expect(try provider.resolve(model: "m").endpoint.apiProtocol == .chatCompletions)
        #expect(try provider.resolve(model: "m", preferring: .anthropicMessages).endpoint.apiProtocol == .anthropicMessages)
        #expect(try provider.resolve(model: "m", preferring: .responses).endpoint.apiProtocol == .chatCompletions)
        #expect(try provider.resolve(model: "claude-x", preferring: .chatCompletions).endpoint.apiProtocol == .anthropicMessages)
        #expect(throws: ModelReferenceError.forcedProtocolUnavailable(provider: "lab", model: "gemini-1", .gemini)) {
            try provider.resolve(model: "gemini-1")
        }
    }

    @Test func parsesReferencesWithNestedSlashes() throws {
        let registry = ProviderRegistry.builtIn
        let claude = try registry.resolve("anthropic/claude-opus-4-6")
        #expect(claude.provider == "anthropic")
        #expect(claude.model == "claude-opus-4-6")
        #expect(claude.endpoint.apiProtocol == .anthropicMessages)
        #expect(claude.profile.effortLevels == ["low", "medium", "high", "max"])
        #expect(claude.profile.reasoningControl == .effort)

        let routed = try registry.resolve("openrouter/anthropic/claude-sonnet-4-6", preferring: .chatCompletions)
        #expect(routed.provider == "openrouter")
        #expect(routed.model == "anthropic/claude-sonnet-4-6")
        #expect(routed.endpoint.apiProtocol == .anthropicMessages)
        #expect(routed.endpoint.baseURL == "https://openrouter.ai/api")

        let other = try registry.resolve("openrouter/meta-llama/llama-4-maverick", preferring: .chatCompletions)
        #expect(other.model == "meta-llama/llama-4-maverick")
        #expect(other.endpoint.apiProtocol == .chatCompletions)

        let o3 = try registry.resolve("openai/o3-mini")
        #expect(o3.endpoint.apiProtocol == .responses)
        #expect(o3.profile.unsupportedParameters?.contains(.temperature) == true)
        #expect(try registry.resolve("openai/gpt-5.1-codex").profile.effortLevels?.first == "none")

        #expect(throws: ModelReferenceError.malformed("gpt-4o")) { try registry.resolve("gpt-4o") }
        #expect(throws: ModelReferenceError.malformed("openai/")) { try registry.resolve("openai/") }
        #expect(throws: ModelReferenceError.unknownProvider("nope")) { try registry.resolve("nope/m") }
    }

    @Test func presetsAreWellFormed() throws {
        let ids = Set(Presets.all.map(\.id))
        #expect(ids == [
            "openai", "chatgpt", "anthropic", "gemini", "antigravity", "deepseek", "moonshot", "moonshot-cn", "kimi-code", "kimi-code-cn",
            "zai", "zai-coding", "zhipu", "zhipu-coding", "minimax", "minimax-cn", "step-plan", "step-plan-cn", "ark-coding",
            "bailian-token-plan", "openrouter", "opencode-zen", "opencode-go", "kilo", "groq", "mistral", "xai", "together", "nvidia",
            "modelscope", "siliconflow", "siliconflow-global", "longcat", "ollama-cloud", "fireworks", "nous", "mimo", "mimo-plan",
            "mimo-plan-sgp", "mimo-plan-ams", "qianfan", "qianfan-plan", "qianfan-plan-team", "tokenhub", "tokenhub-intl", "tencent-plan",
            "tencent-plan-intl", "huawei-maas", "huawei-plan", "qwen-token-plan", "qwencloud-token-plan", "dashscope", "dashscope-cn",
            "qwencloud", "stepfun", "stepfun-cn", "ark", "ark-agent", "commandcode", "aihubmix", "302ai", "cherryin", "pipellm", "ollama",
            "lmstudio", "meta", "teleai", "nebius", "synthetic", "aiand", "llamacpp",
        ])
        for provider in Presets.all {
            #expect(!provider.endpoints.isEmpty)
            for endpoint in provider.endpoints {
                #expect(BaseURL(endpoint.baseURL) != nil, "\(provider.id): \(endpoint.baseURL)")
                #expect(endpoint.trustedOrigins.contains(endpoint.system))
            }
        }
        #expect(Presets.ollama.endpoints.allSatisfy { $0.auth == .none })
        #expect(try ProviderRegistry.builtIn.resolve("moonshot/kimi-k2-thinking").profile.reasoningControl == .uncontrolled)
        #expect(try ProviderRegistry.builtIn.resolve("deepseek/deepseek-chat", preferring: .anthropicMessages).endpoint.trustedOrigins
            == ["deepseek", "anthropic"])
    }

    @Test func plansHaveEndpointsOfTheirOwn() throws {
        func url(_ reference: String, _ api: APIProtocol) throws -> String {
            try ProviderRegistry.builtIn.resolve(reference, preferring: api).endpoint.baseURL
        }
        #expect(try url("zai-coding/glm-4.6", .chatCompletions) == "https://api.z.ai/api/coding/paas/v4")
        #expect(try url("zai-coding/glm-4.6", .responses) == "https://api.z.ai/api/v1")
        #expect(try url("zai/glm-4.6", .chatCompletions) == "https://api.z.ai/api/paas/v4")
        // Pay as you go has no Responses endpoint: the first one serves.
        #expect(try url("zai/glm-4.6", .responses) == "https://api.z.ai/api/paas/v4")
        #expect(try url("zhipu-coding/glm-4.6", .anthropicMessages) == "https://open.bigmodel.cn/api/anthropic")
        #expect(try url("kimi-code/kimi-for-coding", .chatCompletions) == "https://api.kimi.ai/coding/v1")
        #expect(try url("kimi-code-cn/kimi-for-coding", .anthropicMessages) == "https://api.kimi.com/coding")
        #expect(try url("moonshot-cn/kimi-k2", .anthropicMessages) == "https://api.moonshot.cn/anthropic")
        #expect(try url("minimax-cn/MiniMax-M2", .responses) == "https://api.minimaxi.com/anthropic")
        #expect(try url("ark-coding/ark-code-latest", .responses) == "https://ark.cn-beijing.volces.com/api/coding/v3")
        #expect(try ProviderRegistry.builtIn.resolve("zai-coding/glm-4.6").profile.reasoningControl == .uncontrolled)
        // OpenCode serves each model on one API, whatever the client speaks.
        func openCode(_ reference: String, _ preferred: APIProtocol) throws -> (APIProtocol, String) {
            let endpoint = try ProviderRegistry.builtIn.resolve(reference, preferring: preferred).endpoint
            return (endpoint.apiProtocol, endpoint.baseURL)
        }
        #expect(try openCode("opencode-go/kimi-k3", .anthropicMessages) == (.chatCompletions, "https://opencode.ai/inference/go/openai/v1"))
        #expect(try openCode("opencode-go/minimax-m3", .chatCompletions) == (.anthropicMessages, "https://opencode.ai/inference/go/anthropic"))
        #expect(try openCode("opencode-go/qwen3.8-max", .responses) == (.anthropicMessages, "https://opencode.ai/inference/go/anthropic"))
        #expect(try openCode("opencode-go/gemini-4-argon", .chatCompletions) == (.gemini, "https://opencode.ai/inference/go/google"))
        #expect(try openCode("opencode-zen/claude-sonnet-4-6", .responses) == (.anthropicMessages, "https://opencode.ai/inference/anthropic"))
        #expect(try openCode("opencode-zen/gpt-5.4", .anthropicMessages) == (.responses, "https://opencode.ai/inference/openai/v1"))
        #expect(try openCode("opencode-zen/grok-4.7", .chatCompletions) == (.responses, "https://opencode.ai/inference/openai/v1"))
        #expect(try openCode("opencode-zen/minimax-m3", .anthropicMessages) == (.chatCompletions, "https://opencode.ai/inference/openai/v1"))
        #expect(try openCode("opencode-zen/qwen3.8-max", .anthropicMessages) == (.chatCompletions, "https://opencode.ai/inference/openai/v1"))
        #expect(try openCode("opencode-zen/qwen3.8-flash", .chatCompletions) == (.anthropicMessages, "https://opencode.ai/inference/anthropic"))
        #expect(try ProviderRegistry.builtIn.resolve("opencode-zen/gpt-5.4").profile.reasoningControl == .effort)
        #expect(try url("tencent-plan/glm-5.3", .anthropicMessages) == "https://tokenhub.tencentmaas.com/plan/anthropic")
        #expect(try url("mimo-plan-sgp/mimo-v2.6-pro", .responses) == "https://token-plan-sgp.xiaomimimo.com/v1")
        #expect(try url("qianfan-plan-team/glm-5", .chatCompletions) == "https://qianfan.baidubce.com/v2/tokenplan/team")
        // Relays: Claude on Messages; PipeLLM's GPT on Responses, the rest on Chat.
        #expect(try url("aihubmix/claude-sonnet-5", .chatCompletions) == "https://aihubmix.com")
        #expect(try url("pipellm/gpt-5.4", .anthropicMessages) == "https://api.pipellm.ai/v1")
        #expect(try url("pipellm/glm-5.3", .anthropicMessages) == "https://api.pipellm.ai/openai/v1")
        #expect(try url("commandcode/kimi-k3", .anthropicMessages) == "https://api.commandcode.ai/provider/v1")
        // DeepSeek's models replay their reasoning on any vendor's Chat API.
        for reference in ["tokenhub/deepseek-v4-pro", "opencode-go/deepseek-v4.1-flash", "qianfan/DeepSeek-V4"] {
            #expect(try ProviderRegistry.builtIn.resolve(reference, preferring: .chatCompletions).profile.transforms?.contains(.replayReasoningContent) == true)
        }
        #expect(try ProviderRegistry.builtIn.resolve("tokenhub/glm-5.3", preferring: .chatCompletions).profile.transforms?.contains(.replayReasoningContent) != true)
        // DashScope answers thinking Qwen models whole only when streamed.
        for reference in ["dashscope/qwen3.8-max", "qwen-token-plan/qwen3.8-max", "bailian-token-plan/qwen3.8-max"] {
            #expect(try ProviderRegistry.builtIn.resolve(reference, preferring: .chatCompletions).profile.streaming == .always)
        }
        let mimo = try ProviderRegistry.builtIn.resolve("mimo-plan/mimo-v2.6-pro", preferring: .anthropicMessages).endpoint
        #expect(mimo.auth == .bearer && mimo.headers["anthropic-version"] == "2023-06-01")
        let huawei = try ProviderRegistry.builtIn.resolve("huawei-plan/glm-5.3", preferring: .anthropicMessages).endpoint
        #expect(huawei.auth == .bearer && huawei.headers["anthropic-version"] == "2023-06-01")
        #expect(try ProviderRegistry.builtIn.resolve("lmstudio/x").endpoint.auth == EndpointAuth.none)
        #expect(try url("modelscope/Qwen/Qwen3-Coder", .anthropicMessages) == "https://api-inference.modelscope.cn/v1")
        #expect(try ProviderRegistry.builtIn.resolve("modelscope/x", preferring: .anthropicMessages).endpoint.apiProtocol == .responses)
        // Vendors' Chat APIs take `max_tokens`; OpenAI's wants the new name.
        for reference in ["step-plan/step-3", "ark-coding/doubao-seed", "nvidia/x", "siliconflow/x", "kilo/x"] {
            #expect(try ProviderRegistry.builtIn.resolve(reference, preferring: .chatCompletions).profile.maxTokensField == .maxTokens)
        }
        #expect(try ProviderRegistry.builtIn.resolve("openai/gpt-4o", preferring: .chatCompletions).profile.maxTokensField == .maxCompletionTokens)
    }

    @Test func onlyOpenAIsChatEndpointAsksForMaxCompletionTokens() {
        for provider in Presets.all {
            for endpoint in provider.endpoints where endpoint.apiProtocol == .chatCompletions {
                // OpenRouter takes either and keeps the client's.
                let expected: MaxTokensField? = switch provider.id {
                case "openai": .maxCompletionTokens
                case "openrouter": nil
                default: .maxTokens
                }
                #expect(endpoint.defaults.maxTokensField == expected, "\(provider.id)")
            }
        }
        let custom = Presets.customEndpoint(system: "relay", apiProtocol: .chatCompletions, baseURL: "http://relay", auth: .bearer)
        #expect(custom.defaults.maxTokensField == .maxTokens)
        let responses = Presets.customEndpoint(system: "relay", apiProtocol: .responses, baseURL: "http://relay", auth: .bearer)
        #expect(responses.defaults.maxTokensField == nil)
    }

    @Test func recentOpenAIModelsAreCalledWithResponsesWhateverTheClientSpeaks() throws {
        for model in ["gpt-5.4", "gpt-5.4-mini", "gpt-5.5", "gpt-5.6-sol", "gpt-6-luna", "gpt-6.3-astra"] {
            #expect(try Presets.openAI.resolve(model: model, preferring: .chatCompletions).endpoint.apiProtocol == .responses)
        }
        for model in ["gpt-5", "gpt-5.1", "gpt-5.2", "gpt-5.3-codex", "gpt-4o", "o3"] {
            #expect(try Presets.openAI.resolve(model: model, preferring: .chatCompletions).endpoint.apiProtocol == .chatCompletions)
        }
        // A relay translates for itself.
        #expect(try Presets.openRouter.resolve(model: "openai/gpt-5.5", preferring: .chatCompletions).endpoint.apiProtocol == .chatCompletions)
    }

    @Test func runtimeRegistrationIsAValue() throws {
        var registry = ProviderRegistry.builtIn
        registry.register(Provider(id: "lab", endpoints: [Self.chat]))
        try registry.addModelRules([ModelRule(.prefix("claude-opus-4-6"), Profile(maxOutputTokens: 777))], to: "anthropic")
        #expect(try registry.resolve("lab/anything").endpoint.baseURL == "https://lab.example/v1")
        // A user's rule wins over a preset's prefix of the same length; the
        // rest of the preset Profile (endpoint defaults) still applies.
        let opus = try registry.resolve("anthropic/claude-opus-4-6")
        #expect(opus.profile.maxOutputTokens == 777)
        #expect(opus.profile.transforms?.contains(.pairToolCalls) == true)
        // The built-in catalog is untouched.
        #expect(ProviderRegistry.builtIn["lab"] == nil)
        #expect(try ProviderRegistry.builtIn.resolve("anthropic/claude-opus-4-6").profile.maxOutputTokens == 128_000)
        #expect(throws: ModelReferenceError.unknownProvider("x")) { try registry.addModelRules([], to: "x") }
    }

    @Test func mergeReplacesOnlySetFields() {
        let base = Profile(maxOutputTokens: 10, effortLevels: ["low"], transforms: [.pairToolCalls])
        let merged = Profile(effortLevels: ["high"], streaming: .always).merged(over: base)
        #expect(merged == Profile(maxOutputTokens: 10, effortLevels: ["high"], streaming: .always, transforms: [.pairToolCalls]))
    }
}
