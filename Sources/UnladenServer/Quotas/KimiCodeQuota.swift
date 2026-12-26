// What a Kimi Code membership has left.

@_spi(Wire) import UnladenCore

struct KimiCodeQuota: QuotaSource {
    /// Up to `/coding/v1`.
    private var base: String

    init?(host: String, base: String) {
        guard ["api.kimi.com", "api.kimi.ai"].contains(host), let root = QuotaReader.prefix(of: base, through: "/coding") else { return nil }
        self.base = root + "/v1"
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        let (status, reply) = try await QuotaReader.get(base + "/usages", bearer: secret, transport: gateway.transport)
        quota.windows = try Self.parse(reply, status: status)
        quota.balance = Self.booster(reply)
    }

    /// Reads `/coding/v1/usages`:
    ///
    ///     {"usage": {"limit": "100", "used": "12", "resetTime": "2026-09-30T05:24:18.44Z"},
    ///      "limits": [{"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
    ///                  "detail": {"limit": "100", "remaining": "88", "resetTime": "…"}}],
    ///      "usages": {"limit_5h": {"used_ratio": 0.43, "reset_time": "…"}, "limit_7d": {…}, "limit_month_total": {…}}}
    ///
    /// `usage` is the week, each of `limits` a shorter window, numbers as
    /// text or numbers, used or remaining. A plan on a monthly allowance
    /// tells shares in `usages` (camelCase too); a window told both ways is
    /// taken from there. `limit_month_code` is the month only when
    /// `limit_month_total` is not given.
    static func parse(_ reply: JSONValue, status: Int) throws -> [QuotaWindow] {
        guard status == 200 else {
            throw QuotaReader.Failure(description: reply["error"]?["message"]?.stringValue ?? reply["message"]?.stringValue ?? "HTTP \(status)")
        }
        var windows: [(minutes: Int, window: QuotaWindow)] = []
        func counted(_ detail: JSONValue?, minutes: Int) {
            guard let detail, let limit = QuotaReader.number(detail["limit"]), limit > 0 else { return }
            guard let used = QuotaReader.number(detail["used"]) ?? QuotaReader.number(detail["remaining"]).map({ limit - $0 }) else { return }
            let reset = ["resetTime", "resetAt", "reset_at", "reset_time"].lazy.compactMap { QuotaReader.milliseconds(detail[$0]) }.first
            windows.append((minutes, QuotaWindow(name: QuotaReader.name(minutes: minutes), used: min(max(used / limit * 100, 0), 100), resetsAt: reset)))
        }
        for limit in reply["limits"]?.arrayValue ?? [] {
            let window = limit["window"]
            let n = Int(QuotaReader.number(window?["duration"]) ?? 0)
            let unit = window?["timeUnit"]?.stringValue ?? ""
            let minutes = unit.contains("MINUTE") ? n : unit.contains("HOUR") ? n * 60 : unit.contains("DAY") ? n * 1440
                : unit.contains("WEEK") ? n * 7 * 1440 : unit.contains("MONTH") ? n * 30 * 1440 : 0
            counted(limit["detail"] ?? window, minutes: minutes)
        }
        counted(reply["usage"], minutes: 7 * 1440)

        let usages = reply["usages"]
        var shares: [(minutes: Int, window: QuotaWindow)] = []
        for (key, camel, minutes) in [
            ("limit_5h", "limit5h", 300), ("limit_7d", "limit7d", 7 * 1440),
            ("limit_month_total", "limitMonthTotal", 30 * 1440), ("limit_month_code", "limitMonthCode", 30 * 1440),
        ] {
            guard let share = usages?[key] ?? usages?[camel], !shares.contains(where: { $0.minutes == minutes }),
                  let ratio = QuotaReader.number(share["used_ratio"]) ?? QuotaReader.number(share["usedRatio"]), ratio.isFinite
            else { continue }
            let reset = ["reset_time", "resetTime", "reset_at", "resetAt"].lazy.compactMap { QuotaReader.milliseconds(share[$0]) }.first
            shares.append((minutes, QuotaWindow(name: QuotaReader.name(minutes: minutes), used: min(max(ratio * 100, 0), 100), resetsAt: reset)))
        }
        if !shares.isEmpty {
            windows.removeAll { window in shares.contains { $0.minutes == window.minutes } }
            windows += shares
        }
        guard !windows.isEmpty else { throw QuotaReader.Failure(description: "no usage in the reply") }
        // Shortest first; one of no known length last.
        return windows.enumerated().sorted { a, b in
            let (x, y) = (a.element.minutes == 0 ? Int.max : a.element.minutes, b.element.minutes == 0 ? Int.max : b.element.minutes)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element.window)
    }
}

extension KimiCodeQuota {
    /// The booster wallet (加油包), spent once the plan's windows are:
    ///
    ///     "booster_wallet": {"balance": {"type": "BOOSTER", "amount": "17500000000", "amountLeft": "9000000000"},
    ///                        "monthlyChargeLimit": {"currency": "CNY", …}}
    ///
    /// Amounts are cents times 10^6; no `amountLeft` is none left. `nil`
    /// when the key has no booster.
    static func booster(_ reply: JSONValue) -> String? {
        guard let wallet = reply["booster_wallet"] ?? reply["boosterWallet"], let balance = wallet["balance"],
              balance["type"]?.stringValue == "BOOSTER", let amount = QuotaReader.number(balance["amount"]), amount > 0
        else { return nil }
        let left = max(QuotaReader.number(balance["amountLeft"]) ?? 0, 0) / 1e8
        let currency = ["monthlyChargeLimit", "monthlyUsed"].lazy.compactMap { wallet[$0]?["currency"]?.stringValue }.first ?? "USD"
        return BalanceQuota.money(BalanceQuota.sign(currency.uppercased()), left)
    }
}
