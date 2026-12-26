import Foundation
import HTTPTypes
import Testing
@_spi(Wire) import UnladenCore
@testable import UnladenServer

/// How each vendor's allowance is asked for with a key, and what an
/// account shows of the reply.
@Suite struct QuotaReadingTests {
    private static let replies: [(path: String, reply: String)] = [
        ("/api/monitor/usage/quota/limit",
         #"{"success":true,"data":{"level":"pro","limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":12}]}}"#),
        ("/api/biz/boosterPack/usage/remaining", #"{"data":{"remainingPercent":85.5,"totalMagnitude":30000,"totalBalance":25650}}"#),
        ("/usages", #"{"usage":{"limit":"100","used":"12"},"booster_wallet":{"balance":{"type":"BOOSTER","amount":"17500000000","amountLeft":"9000000000"}}}"#),
        ("/v1/token_plan/remains",
         #"{"model_remains":[{"model_name":"general","current_interval_remaining_percent":88}],"base_resp":{"status_code":0}}"#),
        ("/go/v1/usage", #"{"usage":{"rolling":{"percent":37}}}"#),
        ("/alpha/billing/credits",
         #"{"credits":{"planId":"individual-goat","monthlyCredits":35},"windowLimits":{"fiveHour":{"used":3,"cap":10}}}"#),
        ("/api/balance", #"{"included":{"weekly":{"remaining_percent":40}},"purchased":{"balance_usd":25}}"#),
        ("/step_plan/v1/usage", #"{"plan":{"name":"Plus"},"quota":{"credit_buckets":[{"total":100,"remaining":25}]}}"#),
        ("/v1/accounts", #"{"balance":7}"#),
        ("/v1/platform/token_plan", #"{"plan_code":"pro","quota":{"total_credits":100,"used_credits":25}}"#),
        ("/user/balance", #"{"balance_infos":[{"currency":"CNY","total_balance":"110.00"}]}"#),
    ]

    private func shown(_ providers: [String], status: Int = 200, body: String? = nil) async -> [String] {
        let upstream = MockUpstream { hit in
            let known = Self.replies.first { hit.path.hasSuffix($0.path) }?.reply
            return reply(status: .init(code: status), body ?? known ?? "{}")
        }
        let gateway = makeGateway(upstream, keys: Dictionary(uniqueKeysWithValues: providers.map { ($0, ["k"]) }))
        let accounts = await gateway.quotas.read(gateway: gateway, refresh: true).map { quota in
            let windows = quota.windows.map { "\($0.name) \(Int($0.used.rounded()))%" + ($0.detail.map { " (\($0))" } ?? "") }
            return "\(quota.provider): " + ([quota.plan, quota.balance, quota.error.map { "error: \($0)" }].compactMap { $0 } + windows).joined(separator: ", ")
        }
        let asked = Set(upstream.requests.map { hit in
            "\(hit.request.authority ?? "")\(hit.path) with \((hit.header("authorization") ?? "").hasPrefix("Bearer ") ? "a bearer" : "the bare key")"
                + (hit.header("x-opencode-session") == nil ? "" : " and a session")
        })
        return accounts + asked.sorted()
    }

    private static let providers = [
        "commandcode", "deepseek", "kimi-code", "mimo-plan", "minimax", "ollama-cloud", "opencode-go", "step-plan-cn", "stepfun",
        "zai", "zai-coding", "zhipu-coding",
    ]

    @Test func whatEachVendorIsAskedAndShows() async {
        let shown = await shown(Self.providers)
        let expected = [
            "commandcode: GOAT, 5 hours 30%, Credits 50% (35.00 / 70.00 credits)",
            "deepseek: ¥110.00",
            "kimi-code: $90.00, 7 days 12%",
            "mimo-plan: pro, Credits 25% (25 / 100 credits)",
            "minimax: Allowance 12%",
            "ollama-cloud: $25.00, 7 days 60%",
            "opencode-go: 5 hours 37%",
            "step-plan-cn: Plus, ¥7.00, Credits 75% (75 / 100 credits)",
            "stepfun: $7.00",
            "zai: Pro, 5 hours 12%",
            "zai-coding: Pro, 5 hours 12%",
            "zhipu-coding: Pro, 5 hours 12%, Booster pack 15% (4350 / 30000 credits)",
        ]
        #expect(Array(shown.prefix(expected.count)) == expected)
        #expect(Array(shown.dropFirst(expected.count)) == [
            "api.commandcode.ai/alpha/billing/credits with a bearer",
            "api.deepseek.com/user/balance with a bearer",
            "api.kimi.ai/coding/v1/usages with a bearer",
            "api.minimax.io/v1/token_plan/remains with a bearer",
            "api.stepfun.ai/v1/accounts with a bearer",
            "api.stepfun.com/step_plan/v1/usage with a bearer",
            "api.stepfun.com/v1/accounts with a bearer",
            "api.z.ai/api/monitor/usage/quota/limit with the bare key",
            "ollama.com/api/balance with a bearer",
            "open.bigmodel.cn/api/biz/boosterPack/usage/remaining with the bare key",
            "open.bigmodel.cn/api/monitor/usage/quota/limit with the bare key",
            "opencode.ai/inference/go/v1/usage with a bearer and a session",
            "token-plan-cn.xiaomimimo.com/v1/platform/token_plan with a bearer",
        ])
    }

    /// MiniMax and Z.ai off its coding endpoints say nothing: a
    /// pay-as-you-go key is told there that it has no plan.
    @Test func aRefusedKey() async {
        let shown = await shown(Self.providers, status: 401, body: #"{"error":{"message":"no such key"}}"#)
        #expect(shown.filter { $0.contains(": ") } == [
            "commandcode: error: no such key",
            "deepseek: error: no such key",
            "kimi-code: error: no such key",
            "mimo-plan: error: no such key",
            "ollama-cloud: error: no such key",
            "opencode-go: error: no such key",
            "step-plan-cn: error: no such key",
            "stepfun: error: no such key",
            "zai-coding: error: no such key",
            "zhipu-coding: error: no such key",
        ])
    }
}
