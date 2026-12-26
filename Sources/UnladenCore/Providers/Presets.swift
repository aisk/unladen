/// The built-in provider catalog, as data.
///
/// Model rules cover current flagship families by id prefix, not every
/// model; anything unmatched gets its endpoint's defaults. Register your own
/// rules or providers on a ``ProviderRegistry`` copy to extend or override.
public enum Presets {
    public static var all: [Provider] {
        [
            openAI, chatGPT, anthropic, gemini, antigravity, deepSeek, moonshot, moonshotChina, kimiCode, kimiCodeChina,
            zai, zaiCoding, zhipu, zhipuCoding, miniMax, miniMaxChina, stepPlan, stepPlanChina, arkCoding, bailianTokenPlan,
            openRouter, openCodeZen, openCodeGo, kilo, groq, mistral, xAI, together, nvidia, modelScope, siliconFlow,
            siliconFlowGlobal, longCat, ollamaCloud, fireworks, nous, miMo, miMoPlan, miMoPlanSingapore, miMoPlanEurope,
            qianfan, qianfanPlan, qianfanPlanTeam, tokenHub, tokenHubGlobal, tencentPlan, tencentPlanGlobal, huaweiMaaS, huaweiPlan,
            qwenTokenPlan, qwenCloudTokenPlan, dashScope, dashScopeChina, qwenCloud, stepFun, stepFunChina, ark, arkAgentPlan,
            commandCode, aiHubMix, ai302, cherryIN, pipeLLM, meta, teleAI, nebius, synthetic, aiAnd, ollama, lmStudio, llamaCpp,
        ]
    }

    // MARK: - Shared profiles

    /// Every upstream gets its tool exchanges mended.
    static let base: [ProfileTransform] = [
        .pairToolCalls, .customToolsToFunctions, .mapReasoningEffort, .dropUnsupportedParams, .boundToolCallIDs,
    ]

    // Parameters each protocol has no field for, declared on every preset
    // endpoint of that protocol: left out with an `unsupported_by_model`
    // warning (reported, not an error under a strict policy) instead of
    // being dropped by the encoder as a loss.

    /// Chat Completions: no `top_k`.
    static let chatGaps: Set<SamplingParameter> = [.topK]
    /// Responses: no seed, stop, top_k, penalties or `n`.
    static let responsesGaps: Set<SamplingParameter> = [.seed, .stop, .topK, .frequencyPenalty, .presencePenalty, .candidateCount]
    /// Anthropic Messages: no seed, penalties, `n` or `response_format`.
    static let anthropicGaps: Set<SamplingParameter> = [.seed, .frequencyPenalty, .presencePenalty, .candidateCount, .responseFormat]
    /// Gemini: no `user`, no way to forbid parallel calls.
    static let geminiGaps: Set<SamplingParameter> = [.user, .parallelToolCalls]

    /// The gaps of `apiProtocol`.
    static func gaps(of apiProtocol: APIProtocol) -> Set<SamplingParameter> {
        switch apiProtocol {
        case .chatCompletions: chatGaps
        case .responses: responsesGaps
        case .anthropicMessages: anthropicGaps
        case .gemini: geminiGaps
        }
    }

    /// An endpoint for a provider the user describes (a relay, a local
    /// server): the transforms every preset endpoint gets, its protocol's
    /// gaps and, for Chat, `max_tokens`; nothing vendor-specific.
    @_spi(Wire) public static func customEndpoint(
        system: String, apiProtocol: APIProtocol, baseURL: String, auth: EndpointAuth, headers: [String: String] = [:],
    ) -> Endpoint {
        var defaults = Profile(unsupportedParameters: gaps(of: apiProtocol), transforms: base)
        if apiProtocol == .chatCompletions { defaults.maxTokensField = .maxTokens }
        return Endpoint(system: system, apiProtocol: apiProtocol, baseURL: baseURL, auth: auth, headers: headers, defaults: defaults)
    }

    /// `provider` with each endpoint's defaults declaring its protocol's gaps.
    static func declaringProtocolGaps(_ provider: Provider) -> Provider {
        var provider = provider
        for i in provider.endpoints.indices {
            let gaps = Profile(unsupportedParameters: gaps(of: provider.endpoints[i].apiProtocol))
            provider.endpoints[i].defaults = provider.endpoints[i].defaults.merged(over: gaps)
        }
        return provider
    }

    /// Claude models before 4.6: budget thinking. Up to four cache
    /// breakpoints, honoured in Chat requests too (relays such as
    /// OpenRouter pass `cache_control` on to Claude).
    static let claudeDefaults = Profile(
        defaultMaxOutputTokens: 16000,
        maxOutputTokens: 64000,
        supportsReasoning: true,
        supportsTools: true,
        supportsImages: true,
        unsupportedParametersWhileReasoning: [.temperature, .topK],
        reasoningControl: .budget,
        effortBudgets: Profile.standardEffortBudgets,
        chatCacheControl: true,
        maxCacheBreakpoints: 4,
    )

    /// Claude model rules, keyed by the id the endpoint uses (`prefix` is
    /// `""` for Anthropic, `"anthropic/"` on OpenRouter).
    static func claudeRules(prefix: String, forcing forced: APIProtocol? = nil) -> [ModelRule] {
        let fourSix = Profile(
            maxOutputTokens: 128_000, reasoningControl: .effort, effortLevels: ["low", "medium", "high", "max"],
            forcedProtocol: forced,
        )
        // Claude 4.7 and later: adaptive thinking only, no sampling params,
        // and thinking left out of the reply unless a summary is asked for.
        let current = Profile(
            maxOutputTokens: 128_000,
            unsupportedParameters: [.temperature, .topP, .topK],
            reasoningControl: .effort,
            effortLevels: ["low", "medium", "high", "xhigh", "max"],
            anthropicThinkingDisplay: true,
            forcedProtocol: forced,
        )
        // Claude 4.5 and 4.6 take a temperature or a top_p, not both.
        let either = Profile(temperatureOrTopP: true)
        func latest(_ stays: ThinkingStaysOn?, forcesTools: Bool? = nil) -> Profile {
            Profile(supportsForcedToolChoice: forcesTools, thinkingStaysOn: stays).merged(over: current).merged(over: claudeDefaults)
        }
        return [
            ModelRule(.prefix(prefix + "claude-"), claudeDefaults.merged(over: Profile(forcedProtocol: forced))),
            ModelRule(.prefix(prefix + "claude-haiku-4-5"), either.merged(over: claudeDefaults).merged(over: Profile(forcedProtocol: forced))),
            ModelRule(.prefix(prefix + "claude-sonnet-4-5"), either.merged(over: claudeDefaults).merged(over: Profile(forcedProtocol: forced))),
            ModelRule(.prefix(prefix + "claude-opus-4-5"), Profile(
                maxOutputTokens: 64000, effortLevels: ["low", "medium", "high"], temperatureOrTopP: true, forcedProtocol: forced,
            ).merged(over: claudeDefaults)),
            ModelRule(.prefix(prefix + "claude-opus-4-6"), either.merged(over: fourSix).merged(over: claudeDefaults)),
            ModelRule(.prefix(prefix + "claude-sonnet-4-6"), either.merged(over: fourSix).merged(over: claudeDefaults)),
            ModelRule(.prefix(prefix + "claude-opus-4-7"), latest(nil)),
            ModelRule(.prefix(prefix + "claude-opus-4-8"), latest(nil)),
            // From here on some refuse `thinking: disabled`, and some a
            // `tool_choice` that forces a call.
            ModelRule(.prefix(prefix + "claude-opus-5"), latest(.aboveHigh)),
            ModelRule(.prefix(prefix + "claude-opus-5-5"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-opus-5-6"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-sonnet-5"), latest(nil)),
            ModelRule(.prefix(prefix + "claude-sonnet-5-5"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-sonnet-5-6"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-haiku-5"), latest(.aboveHigh)),
            ModelRule(.prefix(prefix + "claude-fable-5"), latest(.always)),
            ModelRule(.prefix(prefix + "claude-fable-5-1"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-fable-5-2"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-mythos-5"), latest(.always)),
            ModelRule(.prefix(prefix + "claude-mythos-5-1"), latest(.always, forcesTools: false)),
            ModelRule(.prefix(prefix + "claude-mythos-5-2"), latest(.always, forcesTools: false)),
        ]
    }

    /// OpenAI reasoning families, with the effort levels each takes. A
    /// generation unknown here gets those of the last one known.
    ///
    /// From GPT-5.4 on, Chat Completions refuses function tools while the
    /// model reasons ("Function tools with reasoning_effort are not
    /// supported"): `recent`, when given, is the protocol those models are
    /// called with instead.
    static func openAIRules(prefix: String, recent: APIProtocol? = nil) -> [ModelRule] {
        let reasoning = Profile(
            supportsReasoning: true,
            unsupportedParameters: [.temperature, .topP, .presencePenalty, .frequencyPenalty],
            reasoningControl: .effort,
        )
        func levels(_ levels: [String], recent: APIProtocol? = nil) -> Profile {
            Profile(effortLevels: levels, forcedProtocol: recent).merged(over: reasoning)
        }
        let fiveTwo = ["none", "low", "medium", "high", "xhigh"]
        let pro = ["medium", "high", "xhigh"]
        let withMax = fiveTwo + ["max"]
        // These cannot stop reasoning.
        let always = ["low", "medium", "high", "xhigh", "max"]
        return [
            ModelRule(.prefix(prefix + "gpt-5"), levels(["minimal", "low", "medium", "high"])),
            ModelRule(.prefix(prefix + "gpt-5-codex"), levels(["low", "medium", "high"])),
            ModelRule(.prefix(prefix + "gpt-5-pro"), levels(["high"])),
            // The ChatGPT model (`gpt-5-chat-latest`): no reasoning, sampling
            // parameters as usual.
            ModelRule(.prefix(prefix + "gpt-5-chat"), Profile(supportsReasoning: false)),
            ModelRule(.prefix(prefix + "gpt-5.1"), levels(["none", "low", "medium", "high"])),
            // Later ChatGPT models reason at one level.
            ModelRule(.prefix(prefix + "gpt-5.1-chat"), levels(["medium"])),
            ModelRule(.prefix(prefix + "gpt-5.2-chat"), levels(["medium"])),
            ModelRule(.prefix(prefix + "gpt-5.3-chat"), levels(["medium"])),
            ModelRule(.prefix(prefix + "gpt-5.2-pro"), levels(pro)),
            ModelRule(.prefix(prefix + "gpt-5.4-pro"), levels(pro, recent: recent)),
            // Of two generation rules that fit, the first one wins.
            ModelRule(.generation(prefix + "gpt-5.", from: 6), levels(withMax, recent: recent)),
            ModelRule(.generation(prefix + "gpt-5.", from: 4), levels(fiveTwo, recent: recent)),
            ModelRule(.generation(prefix + "gpt-5.", from: 2), levels(fiveTwo)),
            ModelRule(.generation(prefix + "gpt-", from: 6), levels(withMax, recent: recent)),
            ModelRule(.prefix(prefix + "gpt-6-astra"), levels(always, recent: recent)),
            ModelRule(.prefix(prefix + "gpt-6.1-sol"), levels(always, recent: recent)),
            // 6.2 and later keep top-level instructions out of the cache.
            ModelRule(.generation(prefix + "gpt-6.", from: 2), Profile(
                transforms: recent == nil ? nil : base + [.instructionsAsInput],
            ).merged(over: levels(always, recent: recent))),
            ModelRule(.prefix(prefix + "o1"), levels(["low", "medium", "high"])),
            ModelRule(.prefix(prefix + "o3"), levels(["low", "medium", "high"])),
            ModelRule(.prefix(prefix + "o4"), levels(["low", "medium", "high"])),
        ]
    }

    /// Gemini models that take a thinking level (3 and later; a budget is
    /// refused), with the levels each takes.
    static func geminiLevelRules(_ base: Profile = Profile()) -> [ModelRule] {
        func levels(_ levels: [String]) -> Profile {
            Profile(reasoningControl: .thinkingLevel, effortLevels: levels).merged(over: base)
        }
        let all = ["minimal", "low", "medium", "high"]
        let fromLow = ["low", "medium", "high"]
        return [
            // Of two generation rules that fit, the first one wins.
            ModelRule(.generation("gemini-", from: 4), levels(fromLow)),
            ModelRule(.generation("gemini-", from: 3), levels(all)),
            ModelRule(.prefix("gemini-3-pro"), levels(fromLow)),
            ModelRule(.prefix("gemini-3.1-pro"), levels(fromLow)),
            ModelRule(.generation("gemini-3.", from: 7), levels(fromLow)),
            ModelRule(.prefix("gemini-4-hydrogen"), levels(fromLow + ["xhigh"])),
            ModelRule(.prefix("gemini-4-neon"), levels(fromLow + ["xhigh"])),
            // Gemini 4 Helium: Google's own name for it has no number.
            ModelRule(.prefix("gemini-helium"), levels(all + ["xhigh"])),
            // Names that follow the newest model.
            ModelRule(.prefix("gemini-flash-latest"), levels(fromLow)),
            ModelRule(.prefix("gemini-flash-lite-latest"), levels(all)),
            ModelRule(.prefix("gemini-pro-latest"), levels(fromLow)),
        ]
    }

    // MARK: - Providers

    public static let openAI = declaringProtocolGaps(Provider(
        id: "openai",
        apiKeyEnvironmentVariables: ["OPENAI_API_KEY"],
        endpoints: [
            Endpoint(system: "openai", apiProtocol: .responses, baseURL: "https://api.openai.com/v1",
                     forwardedHeaders: ["openai-organization", "openai-project"], defaults: Profile(transforms: base)),
            Endpoint(system: "openai", apiProtocol: .chatCompletions, baseURL: "https://api.openai.com/v1",
                     forwardedHeaders: ["openai-organization", "openai-project"],
                     defaults: Profile(maxTokensField: .maxCompletionTokens, transforms: base)),
        ],
        models: openAIRules(prefix: "", recent: .responses),
    ))

    /// A ChatGPT plan used through OpenAI's API, as OpenAI's "Sign in with
    /// ChatGPT" lets an app on the user's own machine: no API key, but the
    /// signed-in account's access token. Streamed, and fitted by
    /// ``ProfileTransform/chatgptSubscription``; the plan's usage limit is
    /// shared with ChatGPT itself.
    public static let chatGPT = declaringProtocolGaps(Provider(
        id: "chatgpt",
        endpoints: [
            Endpoint(system: "openai", apiProtocol: .responses, baseURL: "https://api.openai.com/v1",
                     defaults: Profile(unsupportedParameters: [.temperature, .topP, .user], streaming: .always,
                                       transforms: base + [.chatgptSubscription]),
                     cacheKeyHeaders: ["session-id", "thread-id"]),
        ],
        models: openAIRules(prefix: ""),
    ))

    public static let anthropic = declaringProtocolGaps(Provider(
        id: "anthropic",
        apiKeyEnvironmentVariables: ["ANTHROPIC_API_KEY"],
        endpoints: [
            Endpoint(system: "anthropic", apiProtocol: .anthropicMessages, baseURL: "https://api.anthropic.com",
                     auth: .anthropic(), forwardedHeaders: ["anthropic-beta", "anthropic-version"],
                     defaults: Profile(transforms: base).merged(over: claudeDefaults)),
        ],
        models: claudeRules(prefix: ""),
    ))

    public static let gemini = vendor("gemini", environment: ["GEMINI_API_KEY", "GOOGLE_API_KEY"], [
        endpoint("gemini", .gemini, "https://generativelanguage.googleapis.com", Profile(
            supportsReasoning: true, supportsTools: true, supportsImages: true,
            // Google's own API refuses the penalties for every model.
            unsupportedParameters: [.presencePenalty, .frequencyPenalty],
            reasoningControl: .budget, effortBudgets: Profile.standardEffortBudgets,
        )),
    ], models: geminiLevelRules(Profile(geminiMissingSignatureFallback: GeminiRequestOptions.skipSignatureValidator)) + [
        // These refuse a thinking budget of 0: 2.5 Pro always did, and
        // `gemini-2.5-flash` is now served by a model that does.
        ModelRule(.prefix("gemini-2.5-pro"), Profile(minimumThinkingBudget: 128)),
        ModelRule(.exact("gemini-2.5-flash"), Profile(minimumThinkingBudget: 128)),
    ])

    /// An Antigravity subscription, signed in with Google, through Google's
    /// Code Assist backend: Gemini's API inside an envelope of its own,
    /// which the gateway adds and removes (UnladenServer's
    /// `CodeAssistTransport`). Gemini, Claude and gpt-oss models, by
    /// Antigravity's own ids. Not an API Google offers to other apps.
    public static let antigravity = vendor("antigravity", [
        endpoint("antigravity", .gemini, "https://daily-cloudcode-pa.googleapis.com", Profile(
            supportsReasoning: true, supportsTools: true, supportsImages: true,
            reasoningControl: .budget, effortBudgets: Profile.standardEffortBudgets, streaming: .always,
            geminiMissingSignatureFallback: GeminiRequestOptions.skipSignatureValidator, geminiSchemaKey: .parameters,
        ), auth: .bearer),
    ], models: [
        ModelRule(.generation("gemini-", from: 3), Profile(reasoningControl: .thinkingLevel, effortLevels: ["minimal", "low", "medium", "high"])),
        ModelRule(.prefix("gemini-pro-agent"), Profile(reasoningControl: .thinkingLevel, effortLevels: ["low", "high"])),
        ModelRule(.prefix("gpt-oss"), Profile(supportsReasoning: false)),
    ])

    public static let deepSeek = declaringProtocolGaps(Provider(
        id: "deepseek",
        apiKeyEnvironmentVariables: ["DEEPSEEK_API_KEY"],
        endpoints: [
            Endpoint(system: "deepseek", apiProtocol: .chatCompletions, baseURL: "https://api.deepseek.com/v1",
                     defaults: Profile(
                        defaultMaxOutputTokens: 8192, maxTokensField: .maxTokens,
                        transforms: base + [.replayReasoningContent, .developerToSystem],
                     )),
            // Takes Claude's signed thinking, its own, and unsigned thinking;
            // effort only through output_config.effort (low/high/max).
            Endpoint(system: "deepseek", apiProtocol: .anthropicMessages, baseURL: "https://api.deepseek.com/anthropic",
                     auth: .anthropic(), trustedOrigins: ["deepseek", "anthropic"],
                     defaults: Profile(
                        defaultMaxOutputTokens: 8192, reasoningControl: .effort, effortLevels: ["low", "high", "max"],
                        acceptsUnsignedThinking: true, transforms: base + [.ensureThinkingOnToolTurns, .textBeforeToolCalls],
                     )),
        ],
    ))

    // MARK: - Vendors' own APIs

    /// One of a vendor's endpoints: the protocol's usual credentials, the
    /// transforms every preset gets, and `profile` over them. Chat
    /// endpoints send `max_tokens`, which these vendors document (OpenAI's
    /// own Chat API is the one that wants `max_completion_tokens`).
    static func endpoint(
        _ system: String, _ apiProtocol: APIProtocol, _ address: String, _ profile: Profile = Profile(),
        auth: EndpointAuth? = nil, headers: [String: String] = [:], sessionHeader: String? = nil,
    ) -> Endpoint {
        var defaults = Profile(transforms: base)
        if apiProtocol == .chatCompletions { defaults.maxTokensField = .maxTokens }
        let usual: EndpointAuth = switch apiProtocol {
        case .anthropicMessages: .anthropic()
        case .gemini: .googleAPIKey
        case .chatCompletions, .responses: .bearer
        }
        return Endpoint(
            system: system, apiProtocol: apiProtocol, baseURL: address, auth: auth ?? usual,
            headers: headers, defaults: profile.merged(over: defaults), sessionHeader: sessionHeader,
        )
    }

    /// An OpenAI-style API at `openAI` (Chat, and Responses when
    /// `responses`) and Anthropic's at `anthropic`, when there is one: with
    /// `x-api-key`, or a Bearer key (`anthropicBearer`) for a vendor not
    /// seen reading `x-api-key` there.
    static func site(
        _ system: String, openAI: String, responses: Bool = false, anthropic: String? = nil, anthropicBearer: Bool = false,
        chat: Profile = Profile(),
    ) -> [Endpoint] {
        var endpoints = [endpoint(system, .chatCompletions, openAI, chat)]
        if responses { endpoints.append(endpoint(system, .responses, openAI)) }
        if let anthropic {
            // A Bearer key carries no `anthropic-version`: it is set here.
            endpoints.append(anthropicBearer
                ? endpoint(system, .anthropicMessages, anthropic, auth: .bearer, headers: ["anthropic-version": "2023-06-01"])
                : endpoint(system, .anthropicMessages, anthropic))
        }
        return endpoints
    }

    /// A provider of `endpoints`, in order of preference.
    static func vendor(
        _ id: String, environment: [String] = [], servesWithoutKey: Bool = false, _ endpoints: [Endpoint], models: [ModelRule] = [],
    ) -> Provider {
        declaringProtocolGaps(Provider(
            id: id, apiKeyEnvironmentVariables: environment, servesWithoutKey: servesWithoutKey, endpoints: endpoints, models: models,
        ))
    }

    /// Kimi's pay-as-you-go API (`moonshot`) and its China site's.
    public static let moonshot = kimi("moonshot", root: "https://api.moonshot.ai", anthropic: "https://api.moonshot.ai/anthropic",
                                      environment: ["MOONSHOT_API_KEY"])
    public static let moonshotChina = kimi("moonshot-cn", root: "https://api.moonshot.cn", anthropic: "https://api.moonshot.cn/anthropic")

    /// A Kimi Code membership's own endpoints, keyed at its console: the
    /// membership's key is not taken by the pay-as-you-go API.
    public static let kimiCode = kimi("kimi-code", root: "https://api.kimi.ai/coding", anthropic: "https://api.kimi.ai/coding")
    public static let kimiCodeChina = kimi("kimi-code-cn", root: "https://api.kimi.com/coding", anthropic: "https://api.kimi.com/coding")

    static func kimi(_ id: String, root: String, anthropic: String, environment: [String] = []) -> Provider {
        vendor(id, environment: environment, [
            // Kimi turns away other vendors' reasoning_details.
            endpoint("moonshot", .chatCompletions, root + "/v1", Profile(transforms: base + [.stripForeignReasoning, .replayReasoningContent])),
            endpoint("moonshot", .anthropicMessages, anthropic, Profile(acceptsUnsignedThinking: true)),
        ], models: [
            // K3 runs at one temperature and top_p, and refuses any other.
            ModelRule(.prefix("kimi-k3"), Profile(unsupportedParameters: [.temperature, .topP])),
            ModelRule(.prefix("kimi-k2"), Profile(supportsReasoning: true, supportsTools: true, reasoningControl: .uncontrolled)),
        ])
    }

    /// Z.ai's and Zhipu's (open.bigmodel.cn) pay-as-you-go APIs, and their
    /// GLM Coding Plans. A plan's key is told it has no balance at the
    /// pay-as-you-go Chat endpoint: the plan has one of its own, and serves
    /// the Responses API too. Both take Anthropic messages at one address.
    public static let zai = glm("zai", host: "https://api.z.ai", coding: false, environment: ["ZAI_API_KEY"])
    public static let zaiCoding = glm("zai-coding", host: "https://api.z.ai", coding: true)
    public static let zhipu = glm("zhipu", host: "https://open.bigmodel.cn", coding: false, environment: ["ZHIPUAI_API_KEY"])
    public static let zhipuCoding = glm("zhipu-coding", host: "https://open.bigmodel.cn", coding: true)

    static func glm(_ id: String, host: String, coding: Bool, environment: [String] = []) -> Provider {
        let chat = endpoint("zhipu", .chatCompletions, host + (coding ? "/api/coding/paas/v4" : "/api/paas/v4"))
        let responses = endpoint("zhipu", .responses, host + "/api/v1")
        let anthropic = endpoint("zhipu", .anthropicMessages, host + "/api/anthropic", Profile(acceptsUnsignedThinking: true))
        let glm = Profile(supportsReasoning: true, supportsTools: true, reasoningControl: .uncontrolled)
        // These stream a tool call's arguments when asked; their -flash,
        // -turbo and vision variants take no such field.
        let streamed = ["glm-4.6", "glm-4.7", "glm-5", "glm-5.1", "glm-5.2", "glm-5.3", "glm-5.4"]
        // From 5.2 on an effort is taken; 5.3 has three, and cannot stop
        // thinking.
        let efforts = [
            "glm-5.2": Profile(reasoningControl: .effort, effortLevels: ["minimal", "low", "medium", "high", "xhigh", "max"]),
            "glm-5.3": Profile(reasoningControl: .effort, effortLevels: ["low", "high", "max"], thinkingStaysOn: .always),
        ].mapValues { $0.merged(over: glm) }
        return vendor(id, environment: environment, coding ? [chat, responses, anthropic] : [chat, anthropic], models: [
            ModelRule(.prefix("glm-"), glm),
        ] + ["glm-5.2", "glm-5.3"].map { ModelRule(.prefix($0), efforts[$0] ?? glm) }
            + streamed.map { ModelRule(.exact($0), Profile(chatToolStream: true).merged(over: efforts[$0] ?? glm)) })
    }

    /// MiniMax, international and China. Its Chat API puts a model's
    /// thinking in the text between `<think>` tags, so Messages comes first.
    public static let miniMax = miniMax("minimax", host: "https://api.minimax.io", environment: ["MINIMAX_API_KEY"])
    public static let miniMaxChina = miniMax("minimax-cn", host: "https://api.minimaxi.com")

    static func miniMax(_ id: String, host: String, environment: [String] = []) -> Provider {
        vendor(id, environment: environment, [
            endpoint("minimax", .anthropicMessages, host + "/anthropic", Profile(acceptsUnsignedThinking: true)),
            endpoint("minimax", .chatCompletions, host + "/v1"),
        ])
    }

    /// StepFun's Step Plan, international and China: served at its own
    /// endpoints, its key refused at the pay-as-you-go ones.
    public static let stepPlan = vendor("step-plan", site(
        "stepfun", openAI: "https://api.stepfun.ai/step_plan/v1", anthropic: "https://api.stepfun.ai/step_plan", anthropicBearer: true,
    ))
    public static let stepPlanChina = vendor("step-plan-cn", site(
        "stepfun", openAI: "https://api.stepfun.com/step_plan/v1", anthropic: "https://api.stepfun.com/step_plan", anthropicBearer: true,
    ))

    /// Volcengine Ark's Coding Plan, with a key of its own; pay as you go
    /// (`/api/v3`) bills apart. Its paths are versioned already.
    public static let arkCoding = vendor("ark-coding", [
        endpoint("volcengine", .chatCompletions, "https://ark.cn-beijing.volces.com/api/coding/v3"),
        endpoint("volcengine", .responses, "https://ark.cn-beijing.volces.com/api/coding/v3"),
        endpoint("volcengine", .anthropicMessages, "https://ark.cn-beijing.volces.com/api/coding"),
    ])

    /// Alibaba Cloud Bailian's Token Plan: its own `sk-sp-` keys, taken
    /// only at its own host.
    public static let bailianTokenPlan = vendor("bailian-token-plan", site(
        "dashscope", openAI: "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
        anthropic: "https://token-plan.cn-beijing.maas.aliyuncs.com/apps/anthropic", chat: dashScopeChat,
    ))

    /// DashScope's Chat API answers a thinking Qwen model whole only with
    /// its thinking off ("parameter.enable_thinking must be set to false
    /// for non-streaming calls"): it is asked streamed, and the reply
    /// given back whole when the client wanted it so.
    static let dashScopeChat = Profile(streaming: .always)

    public static let openRouter = declaringProtocolGaps(Provider(
        id: "openrouter",
        apiKeyEnvironmentVariables: ["OPENROUTER_API_KEY"],
        endpoints: [
            Endpoint(system: "openrouter", apiProtocol: .chatCompletions, baseURL: "https://openrouter.ai/api/v1",
                     forwardedHeaders: ["http-referer", "x-title"], defaults: Profile(transforms: base)),
            Endpoint(system: "openrouter", apiProtocol: .anthropicMessages, baseURL: "https://openrouter.ai/api",
                     auth: .bearer, forwardedHeaders: ["http-referer", "x-title", "anthropic-beta"],
                     defaults: Profile(defaultMaxOutputTokens: 16000, transforms: base)),
        ],
        // Claude goes through Messages, which keeps cache breakpoints.
        models: claudeRules(prefix: "anthropic/", forcing: .anthropicMessages) + openAIRules(prefix: "openai/"),
    ))

    /// OpenCode Zen, pay as you go with an OpenCode key. Its free models
    /// are for OpenCode alone, and are turned away from other clients.
    public static let openCodeZen = openCode("opencode-zen", root: "https://opencode.ai/inference", messages: [
        .exact("qwen3.5-plus"), .exact("qwen3.6-plus"), .exact("qwen3.8-flash"),
    ])

    /// OpenCode Go, a subscription to open coding models, for coding
    /// agents that name themselves and each conversation.
    public static let openCodeGo = openCode("opencode-go", root: "https://opencode.ai/inference/go", messages: [
        .prefix("qwen"), .exact("minimax-m3"),
    ])

    /// OpenCode's gateway: it routes and caches by the conversation named
    /// in `x-opencode-session`, and refuses a request without one.
    ///
    /// It serves each model on one API and turns it away on the others, as
    /// its model list (`/openai/v1/models`) says under each model's `api`:
    /// Claude and the `messages` models on Anthropic's, GPT, Grok and Muse
    /// on Responses, Gemini on generateContent, the rest on Chat.
    static func openCode(_ id: String, root: String, messages: [ModelMatch]) -> Provider {
        func at(_ apiProtocol: APIProtocol, _ address: String) -> Endpoint {
            endpoint("opencode", apiProtocol, address, headers: ["user-agent": "unladen"], sessionHeader: "x-opencode-session")
        }
        func on(_ apiProtocol: APIProtocol, _ profile: Profile = Profile()) -> Profile {
            Profile(forcedProtocol: apiProtocol).merged(over: profile)
        }
        let responses = openAIRules(prefix: "").map { ModelRule($0.match, on(.responses, $0.profile)) }
            + ["gpt-", "grok-", "muse-"].map { ModelRule(.prefix($0), on(.responses)) }
        return vendor(id, [
            at(.chatCompletions, root + "/openai/v1"), at(.responses, root + "/openai/v1"),
            at(.anthropicMessages, root + "/anthropic"), at(.gemini, root + "/google"),
        ], models: claudeRules(prefix: "", forcing: .anthropicMessages) + responses
            + messages.map { ModelRule($0, on(.anthropicMessages)) }
            + [ModelRule(.prefix("gemini-"), on(.gemini)), ModelRule(.pattern("*"), on(.chatCompletions))])
    }

    /// Kilo Code's gateway, OpenRouter's API: its free models (`…:free`,
    /// `kilo-auto/free`) answer anyone, a limited number of requests an
    /// hour from one address; a Kilo key reaches the rest. It keys its
    /// prompt cache on the task named in `x-kilocode-taskid`: the
    /// conversation.
    public static let kilo = vendor("kilo", servesWithoutKey: true, [
        endpoint("kilo", .chatCompletions, "https://api.kilo.ai/api/openrouter", sessionHeader: "x-kilocode-taskid"),
    ])

    public static let groq = vendor("groq", environment: ["GROQ_API_KEY"], [
        endpoint("groq", .chatCompletions, "https://api.groq.com/openai/v1", Profile(transforms: base + [.flattenTextParts])),
    ])

    public static let mistral = vendor("mistral", environment: ["MISTRAL_API_KEY"], [
        // 422 extra_forbidden on any field it does not know.
        endpoint("mistral", .chatCompletions, "https://api.mistral.ai/v1", Profile(
            strictUnknownFields: true, chatStreamUsage: false, transforms: base + [.mistralToolIDs],
        )),
    ])

    public static let xAI = vendor("xai", environment: ["XAI_API_KEY"], [
        endpoint("xai", .responses, "https://api.x.ai/v1", Profile(transforms: base + [.requiredInObjectSchemas])),
        endpoint("xai", .chatCompletions, "https://api.x.ai/v1", Profile(transforms: base + [.requiredInObjectSchemas])),
    ], models: [
        // Every Grok refuses penalties, and all but 4.20's non-reasoning
        // one a stop sequence.
        ModelRule(.prefix("grok-"), Profile(unsupportedParameters: [.presencePenalty, .frequencyPenalty, .stop])),
        ModelRule(.prefix("grok-4.20"), Profile(
            supportsReasoning: true, unsupportedParameters: [.presencePenalty, .frequencyPenalty], reasoningControl: .uncontrolled,
        )),
        // Grok 4 reasons always and takes no effort.
        ModelRule(.prefix("grok-4"), Profile(
            supportsReasoning: true,
            unsupportedParameters: [.presencePenalty, .frequencyPenalty, .stop],
            reasoningControl: .uncontrolled,
        )),
    ] + (["grok-4.5", "grok-4.6", "grok-4.7", "grok-4.8", "grok-4.9"].map(ModelMatch.prefix) + [.generation("grok-", from: 5)]).map {
        // From 4.5 on an effort is taken, and reasoning cannot be stopped.
        ModelRule($0, Profile(
            supportsReasoning: true,
            unsupportedParameters: [.presencePenalty, .frequencyPenalty, .stop],
            reasoningControl: .effort,
            effortLevels: ["low", "medium", "high", "xhigh"],
        ))
    })

    public static let together = vendor("together", environment: ["TOGETHER_API_KEY"], [
        endpoint("together", .chatCompletions, "https://api.together.xyz/v1"),
    ])

    /// NVIDIA's hosted NIM models, free to try with a developer key.
    public static let nvidia = vendor("nvidia", environment: ["NVIDIA_API_KEY"], [
        endpoint("nvidia", .chatCompletions, "https://integrate.api.nvidia.com/v1"),
    ])

    /// ModelScope's API-Inference, with a ModelScope access token: a
    /// number of free calls a day. Responses comes first: its replies say
    /// what was read from the cache and what the model reasoned, which the
    /// same models' Chat replies leave out.
    public static let modelScope = vendor("modelscope", environment: ["MODELSCOPE_API_KEY"], [
        endpoint("modelscope", .responses, "https://api-inference.modelscope.cn/v1"),
        endpoint("modelscope", .chatCompletions, "https://api-inference.modelscope.cn/v1"),
    ])

    /// SiliconFlow, China and international: separate accounts and keys,
    /// some models free.
    public static let siliconFlow = vendor("siliconflow", environment: ["SILICONFLOW_API_KEY"], [
        endpoint("siliconflow", .chatCompletions, "https://api.siliconflow.cn/v1"),
    ])
    public static let siliconFlowGlobal = vendor("siliconflow-global", [
        endpoint("siliconflow", .chatCompletions, "https://api.siliconflow.com/v1"),
    ])

    // MARK: - More vendors and plans

    /// Meituan's LongCat API platform: a free allowance of tokens a day.
    public static let longCat = vendor("longcat", environment: ["LONGCAT_API_KEY"], site(
        "longcat", openAI: "https://api.longcat.chat/openai/v1", responses: true, anthropic: "https://api.longcat.chat/anthropic",
    ))

    /// Ollama's cloud models, with an ollama.com key; a free tier.
    public static let ollamaCloud = vendor("ollama-cloud", environment: ["OLLAMA_API_KEY"], [
        endpoint("ollama", .chatCompletions, "https://ollama.com/v1", Profile(transforms: base + [.flattenTextParts])),
        endpoint("ollama", .anthropicMessages, "https://ollama.com", Profile(acceptsUnsignedThinking: true),
                 auth: .bearer, headers: ["anthropic-version": "2023-06-01"]),
    ])

    public static let fireworks = vendor("fireworks", environment: ["FIREWORKS_API_KEY"], site(
        "fireworks", openAI: "https://api.fireworks.ai/inference/v1",
    ))

    /// Nous Research's Portal: model ids are `vendor/model`. Its Messages
    /// API serves Anthropic's models alone, so it is not used.
    public static let nous = vendor("nous", environment: ["NOUS_API_KEY"], site(
        "nous", openAI: "https://inference-api.nousresearch.com/v1",
    ))

    /// Xiaomi MiMo: pay as you go, and the Token Plan, whose key is spent
    /// only at its region's own host.
    public static let miMo = vendor("mimo", environment: ["MIMO_API_KEY"], miMoSite("api"))
    public static let miMoPlan = vendor("mimo-plan", miMoSite("token-plan-cn"))
    public static let miMoPlanSingapore = vendor("mimo-plan-sgp", miMoSite("token-plan-sgp"))
    public static let miMoPlanEurope = vendor("mimo-plan-ams", miMoSite("token-plan-ams"))
    static func miMoSite(_ host: String) -> [Endpoint] {
        site("mimo", openAI: "https://\(host).xiaomimimo.com/v1", responses: true, anthropic: "https://\(host).xiaomimimo.com/anthropic",
             anthropicBearer: true)
    }

    /// Baidu Qianfan: pay as you go, and the Token Plan's personal and
    /// enterprise plans, each on a key of its own.
    public static let qianfan = vendor("qianfan", environment: ["QIANFAN_API_KEY"], site(
        "qianfan", openAI: "https://qianfan.baidubce.com/v2", responses: true, anthropic: "https://qianfan.baidubce.com/anthropic",
    ))
    public static let qianfanPlan = vendor("qianfan-plan", qianfanPlanSite("personal"))
    public static let qianfanPlanTeam = vendor("qianfan-plan-team", qianfanPlanSite("team"))
    static func qianfanPlanSite(_ plan: String) -> [Endpoint] {
        site("qianfan", openAI: "https://qianfan.baidubce.com/v2/tokenplan/" + plan, responses: true,
             anthropic: "https://qianfan.baidubce.com/anthropic/tokenplan/" + plan)
    }

    /// Tencent Cloud TokenHub: pay as you go in China and abroad, each on
    /// its own key, and the Token Plan (`sk-tp-` keys) under `/plan`; the
    /// enterprise plan is sold abroad too.
    public static let tokenHub = vendor("tokenhub", environment: ["TOKENHUB_API_KEY"], tokenHubSite("tokenhub", plan: false))
    public static let tokenHubGlobal = vendor("tokenhub-intl", tokenHubSite("tokenhub-intl", plan: false))
    public static let tencentPlan = vendor("tencent-plan", tokenHubSite("tokenhub", plan: true))
    public static let tencentPlanGlobal = vendor("tencent-plan-intl", tokenHubSite("tokenhub-intl", plan: true))
    static func tokenHubSite(_ host: String, plan: Bool) -> [Endpoint] {
        let root = "https://\(host).tencentmaas.com"
        return plan
            ? site("tencent", openAI: root + "/plan/v3", responses: true, anthropic: root + "/plan/anthropic", anthropicBearer: true)
            : site("tencent", openAI: root + "/v1", responses: true, anthropic: root, anthropicBearer: true)
    }

    /// Huawei Cloud MaaS: pay as you go, and the Token Plan, whose quota is
    /// spent only under `/plan`. It reads the key from `Authorization`.
    public static let huaweiMaaS = vendor("huawei-maas", site(
        "huawei", openAI: "https://api.modelarts-maas.com/openai/v1", anthropic: "https://api.modelarts-maas.com/anthropic", anthropicBearer: true,
    ))
    public static let huaweiPlan = vendor("huawei-plan", site(
        "huawei", openAI: "https://api.modelarts-maas.com/plan/v2", anthropic: "https://api.modelarts-maas.com/plan/anthropic", anthropicBearer: true,
    ))

    /// Alibaba's Token Plan as the Qwen AI platform and Qwen Cloud sell it,
    /// each on a key only its own host takes.
    public static let qwenTokenPlan = vendor("qwen-token-plan", site(
        "dashscope", openAI: "https://token-plan.maas.qianwenaiapi.com/compatible-mode/v1",
        anthropic: "https://token-plan.maas.qianwenaiapi.com/apps/anthropic", chat: dashScopeChat,
    ))
    public static let qwenCloudTokenPlan = vendor("qwencloud-token-plan", site(
        "dashscope", openAI: "https://token-plan.maas.qwencloudapi.com/compatible-mode/v1",
        anthropic: "https://token-plan.maas.qwencloudapi.com/apps/anthropic", chat: dashScopeChat,
    ))

    /// Alibaba Cloud Model Studio (DashScope) pay as you go, international
    /// and China, and Qwen Cloud's (Singapore).
    public static let dashScope = vendor("dashscope", environment: ["DASHSCOPE_API_KEY"], site(
        "dashscope", openAI: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1", anthropic: "https://dashscope-intl.aliyuncs.com/apps/anthropic", chat: dashScopeChat,
    ))
    public static let dashScopeChina = vendor("dashscope-cn", site(
        "dashscope", openAI: "https://dashscope.aliyuncs.com/compatible-mode/v1", anthropic: "https://dashscope.aliyuncs.com/apps/anthropic", chat: dashScopeChat,
    ))
    public static let qwenCloud = vendor("qwencloud", site(
        "dashscope", openAI: "https://ap-southeast-1.maas.qwencloudapi.com/compatible-mode/v1",
        anthropic: "https://ap-southeast-1.maas.qwencloudapi.com/apps/anthropic", chat: dashScopeChat,
    ))

    /// StepFun pay as you go (the Step Plan is `step-plan`).
    public static let stepFun = vendor("stepfun", environment: ["STEPFUN_API_KEY"], site(
        "stepfun", openAI: "https://api.stepfun.ai/v1", anthropic: "https://api.stepfun.ai", anthropicBearer: true,
    ))
    public static let stepFunChina = vendor("stepfun-cn", site(
        "stepfun", openAI: "https://api.stepfun.com/v1", anthropic: "https://api.stepfun.com", anthropicBearer: true,
    ))

    /// Volcengine Ark pay as you go, and its Agent Plan (the Coding Plan is
    /// `ark-coding`). Their paths are versioned already.
    public static let ark = vendor("ark", environment: ["ARK_API_KEY"], site(
        "volcengine", openAI: "https://ark.cn-beijing.volces.com/api/v3", responses: true,
    ))
    public static let arkAgentPlan = vendor("ark-agent", site(
        "volcengine", openAI: "https://ark.cn-beijing.volces.com/api/plan/v3", responses: true,
        anthropic: "https://ark.cn-beijing.volces.com/api/plan",
    ))

    // MARK: - More relays

    /// Command Code's provider API: Claude on Messages alone, the rest on
    /// Chat and Responses. It reads the key from `Authorization`.
    public static let commandCode = vendor("commandcode", site(
        "commandcode", openAI: "https://api.commandcode.ai/provider/v1", responses: true,
        anthropic: "https://api.commandcode.ai/provider", anthropicBearer: true,
    ), models: claudeRules(prefix: "", forcing: .anthropicMessages) + [ModelRule(.pattern("*"), Profile(forcedProtocol: .chatCompletions))])

    /// Relays with Anthropic's API beside OpenAI's: Claude goes through
    /// Messages, which keeps cache breakpoints.
    public static let aiHubMix = vendor("aihubmix", environment: ["AIHUBMIX_API_KEY"], site(
        "aihubmix", openAI: "https://aihubmix.com/v1", anthropic: "https://aihubmix.com",
    ), models: claudeRules(prefix: "", forcing: .anthropicMessages))
    public static let ai302 = vendor("302ai", site(
        "302ai", openAI: "https://api.302.ai/v1", anthropic: "https://api.302.ai",
    ), models: claudeRules(prefix: "", forcing: .anthropicMessages))
    public static let cherryIN = vendor("cherryin", site(
        "cherryin", openAI: "https://open.cherryin.ai/v1", responses: true, anthropic: "https://open.cherryin.ai",
    ), models: claudeRules(prefix: "", forcing: .anthropicMessages))

    /// PipeLLM: every model on its Chat converter; GPT on its own Responses
    /// API and Claude on its own Messages API, which serve their family
    /// alone.
    public static let pipeLLM = vendor("pipellm", [
        endpoint("pipellm", .chatCompletions, "https://api.pipellm.ai/openai/v1"),
        endpoint("pipellm", .responses, "https://api.pipellm.ai/v1"),
        endpoint("pipellm", .anthropicMessages, "https://api.pipellm.ai", auth: .bearer, headers: ["anthropic-version": "2023-06-01"]),
    ], models: claudeRules(prefix: "", forcing: .anthropicMessages)
        + openAIRules(prefix: "").map { ModelRule($0.match, Profile(forcedProtocol: .responses).merged(over: $0.profile)) }
        + [ModelRule(.prefix("gpt-"), Profile(forcedProtocol: .responses)), ModelRule(.pattern("*"), Profile(forcedProtocol: .chatCompletions))])

    // MARK: - Local servers

    /// Meta's Model API: the Muse models, which reason always (`none` is
    /// refused; the lowest level is `minimal`).
    public static let meta = vendor("meta", environment: ["META_API_KEY"], site(
        "meta", openAI: "https://api.meta.ai/v1", responses: true,
    ), models: [
        ModelRule(.prefix("muse-"), Profile(
            supportsReasoning: true, reasoningControl: .effort, effortLevels: ["minimal", "low", "medium", "high", "xhigh"],
            thinkingStaysOn: .always,
        )),
    ])

    /// China Telecom's 星辰 MaaS.
    public static let teleAI = vendor("teleai", site(
        "teleai", openAI: "https://api-maas.teleai.com.cn/v1", responses: true, anthropic: "https://api-maas.teleai.com.cn", anthropicBearer: true,
    ))

    /// Nebius Token Factory: open models by `vendor/model` ids.
    public static let nebius = vendor("nebius", environment: ["NEBIUS_API_KEY"], site(
        "nebius", openAI: "https://api.tokenfactory.nebius.com/v1",
    ))

    public static let synthetic = vendor("synthetic", environment: ["SYNTHETIC_API_KEY"], site(
        "synthetic", openAI: "https://api.synthetic.new/openai/v1", anthropic: "https://api.synthetic.new/anthropic", anthropicBearer: true,
    ))

    public static let aiAnd = vendor("aiand", site(
        "aiand", openAI: "https://api.aiand.com/v1", anthropic: "https://api.aiand.com", anthropicBearer: true,
    ))

    /// llama.cpp's `llama-server`, on its port since it left 8080.
    public static let llamaCpp = vendor("llamacpp", [
        endpoint("llamacpp", .chatCompletions, "http://localhost:9931/v1", auth: EndpointAuth.none),
        endpoint("llamacpp", .anthropicMessages, "http://localhost:9931", Profile(acceptsUnsignedThinking: true), auth: EndpointAuth.none),
    ])

    public static let lmStudio = vendor("lmstudio", [
        endpoint("lmstudio", .chatCompletions, "http://localhost:1234/v1", auth: EndpointAuth.none),
    ])

    public static let ollama = vendor("ollama", [
        endpoint("ollama", .chatCompletions, "http://localhost:11434/v1", Profile(transforms: base + [.flattenTextParts]), auth: EndpointAuth.none),
        endpoint("ollama", .anthropicMessages, "http://localhost:11434", Profile(acceptsUnsignedThinking: true), auth: EndpointAuth.none),
    ])
}
