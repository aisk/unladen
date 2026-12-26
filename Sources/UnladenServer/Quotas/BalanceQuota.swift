// What is left to spend on pay-as-you-go accounts that tell a key their balance.

@_spi(Wire) import UnladenCore

enum BalanceQuota {
    /// Where a pay-as-you-go account's balance is asked, with the key as a
    /// Bearer, and how its reply reads.
    enum Source: QuotaSource, Equatable {
        case deepSeek
        /// Kimi's API: China's in yuan, the international one in dollars.
        case moonshot(host: String, sign: String)
        case openRouter
        /// StepFun, pay as you go or a Step Plan's key (what it spends past
        /// the plan).
        case stepFun(host: String, sign: String)
        case modelScope
        case aiHubMix
        /// Xiaomi MiMo, pay as you go.
        case miMo

        static func of(host: String) -> Source? {
            switch host {
            case "api.deepseek.com": .deepSeek
            case "api.moonshot.cn": .moonshot(host: host, sign: "¥")
            case "api.moonshot.ai": .moonshot(host: host, sign: "$")
            case "openrouter.ai": .openRouter
            case "api.stepfun.com": .stepFun(host: host, sign: "¥")
            case "api.stepfun.ai": .stepFun(host: host, sign: "$")
            case "api-inference.modelscope.cn": .modelScope
            case "aihubmix.com": .aiHubMix
            case "api.xiaomimimo.com": .miMo
            default: nil
            }
        }

        func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
            let (status, reply) = try await QuotaReader.get(address, bearer: secret, transport: gateway.transport)
            (quota.balance, quota.balanceDetail) = try parse(reply, status: status)
        }

        var address: String {
            switch self {
            case .deepSeek: "https://api.deepseek.com/user/balance"
            case .moonshot(let host, _): "https://\(host)/v1/users/me/balance"
            case .openRouter: "https://openrouter.ai/api/v1/credits"
            case .stepFun(let host, _): "https://\(host)/v1/accounts"
            case .modelScope: "https://modelscope.cn/openapi/v1/magicubes/balance"
            case .aiHubMix: "https://aihubmix.com/dashboard/billing/remain"
            case .miMo: "https://api.xiaomimimo.com/v1/platform/balance"
            }
        }

        func parse(_ reply: JSONValue, status: Int) throws -> (balance: String, detail: String?) {
            guard status == 200 else { throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? "HTTP \(status)") }
            func amount(_ value: JSONValue?) throws -> Double {
                guard let value = QuotaReader.number(value) else {
                    throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? "no balance in the reply")
                }
                return value
            }
            switch self {
            case .deepSeek:
                return try BalanceQuota.deepSeek(reply)
            case .moonshot(_, let sign):
                return (money(sign, try amount(reply["data"]?["available_balance"])), nil)
            case .openRouter:
                let left = try amount(reply["data"]?["total_credits"]) - (QuotaReader.number(reply["data"]?["total_usage"]) ?? 0)
                return (money("$", left), nil)
            case .stepFun(_, let sign):
                return (money(sign, try amount(reply["balance"])), nil)
            case .modelScope:
                // What running tasks have frozen is not available.
                return (BalanceQuota.decimals(try amount(reply["data"]?["available_balance"]), places: 0) + " 魔粒", nil)
            case .miMo:
                // `total_available` is cash, gifts and the credit line together.
                let parts = (reply["balance_infos"]?.arrayValue ?? []).compactMap { info in
                    QuotaReader.number(info["total_available"]).map { money(BalanceQuota.sign(info["currency"]?.stringValue?.uppercased() ?? ""), $0) }
                }
                guard !parts.isEmpty else { throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? "no balance in the reply") }
                return (parts.joined(separator: " · "), nil)
            case .aiHubMix:
                // What is left on the key, despite the name; -1, or lately
                // 100000000: the key has no limit, and the account's balance
                // is not told to a key.
                let left = try amount(reply["total_usage"])
                guard left >= 0, left < 100_000_000 else {
                    throw QuotaReader.Failure(description: "This key has no limit; AiHubMix tells a key only what is left on it.")
                }
                return (money("$", left), nil)
            }
        }

        private func money(_ sign: String, _ value: Double) -> String { BalanceQuota.money(sign, value) }
    }

    /// Reads
    ///
    ///     {"is_available": true, "balance_infos": [{"currency": "CNY", "total_balance": "110.00",
    ///       "granted_balance": "10.00", "topped_up_balance": "100.00"}]}
    ///
    /// The currencies come in no fixed order: those with money left go
    /// first, then by code, so a card does not swap them between reads.
    static func deepSeek(_ reply: JSONValue) throws -> (balance: String, detail: String?) {
        var amounts: [(code: String, total: Double, granted: Double?, topped: Double?)] = []
        for info in reply["balance_infos"]?.arrayValue ?? [] {
            guard let total = QuotaReader.number(info["total_balance"]) else { continue }
            amounts.append(((info["currency"]?.stringValue ?? "").uppercased(), total,
                            QuotaReader.number(info["granted_balance"]), QuotaReader.number(info["topped_up_balance"])))
        }
        guard !amounts.isEmpty else { throw QuotaReader.Failure(description: message(reply) ?? "no balance in the reply") }
        amounts.sort { ($0.total > 0) != ($1.total > 0) ? $0.total > 0 : $0.code < $1.code }
        let balance = amounts.map { money(sign($0.code), $0.total) }.joined(separator: " · ")
        let parts = amounts.compactMap { a -> String? in
            guard let granted = a.granted, granted != 0, let topped = a.topped else { return nil }
            return "granted \(money(sign(a.code), granted)) · topped up \(money(sign(a.code), topped))"
        }
        return (balance, parts.isEmpty ? nil : parts.joined(separator: " · "))
    }

    static func sign(_ code: String) -> String {
        switch code {
        case "CNY", "RMB": "¥"
        case "USD": "$"
        case "": ""
        default: code + " "
        }
    }

    static func money(_ sign: String, _ value: Double) -> String {
        (value < 0 ? "-" : "") + sign + decimals(abs(value))
    }

    /// `value` with `places` decimals (0 or 2): 27.5 → "27.50".
    static func decimals(_ value: Double, places: Int = 2) -> String {
        guard places > 0 else { return "\(Int(value.rounded()))" }
        let cents = Int((value * 100).rounded())
        let rest = cents % 100
        return "\(cents / 100)." + (rest < 10 ? "0" : "") + "\(rest)"
    }

    static func message(_ reply: JSONValue) -> String? {
        reply["error"]?["message"]?.stringValue ?? reply["error"]?.stringValue ?? reply["message"]?.stringValue
    }
}
