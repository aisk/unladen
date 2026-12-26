// What an Ollama Cloud key has left of its plan's allowance, and its bought credits.

@_spi(Wire) import UnladenCore

struct OllamaCloudQuota: QuotaSource {
    init?(host: String) {
        guard host == "ollama.com" else { return nil }
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        let (status, reply) = try await QuotaReader.get(Self.address, bearer: secret, transport: gateway.transport)
        quota.windows = try Self.parse(reply, status: status)
        quota.balance = Self.balance(reply)
    }

    static let address = "https://ollama.com/api/balance"

    /// Reads
    ///
    ///     {"included": {"balance_usd": 72.5, "allowance_usd": 100,
    ///        "period": {"from": "2026-09-15T09:30:00Z", "until": "2026-10-15T09:30:00Z"}},
    ///      "purchased": {"balance_usd": 25.0}}
    ///
    /// or, on an early plan, limits as what is left of them:
    ///
    ///     {"included": {"session": {"remaining_percent": 75, "resets_at": "…"},
    ///                   "weekly": {"remaining_percent": 40, "resets_at": "…"}}}
    ///
    /// Credits bought on top are spent once the allowance is.
    static func parse(_ reply: JSONValue, status: Int) throws -> [QuotaWindow] {
        guard status == 200 else {
            throw QuotaReader.Failure(description: reply["error"]?.stringValue ?? reply["error"]?["message"]?.stringValue ?? "HTTP \(status)")
        }
        guard let included = reply["included"], included.objectValue != nil else { return [] }
        var windows: [QuotaWindow] = []
        for (key, name) in [("session", "Session"), ("weekly", "7 days")] {
            guard let limit = included[key], let left = QuotaReader.number(limit["remaining_percent"]) else { continue }
            windows.append(QuotaWindow(name: name, used: min(max(100 - left, 0), 100), resetsAt: QuotaReader.milliseconds(limit["resets_at"])))
        }
        if let allowance = QuotaReader.number(included["allowance_usd"]), allowance > 0,
           let left = QuotaReader.number(included["balance_usd"]) {
            let used = min(max(allowance - left, 0), allowance)
            let from = QuotaReader.milliseconds(included["period"]?["from"])
            let until = QuotaReader.milliseconds(included["period"]?["until"])
            windows.append(QuotaWindow(
                name: from.flatMap { f in until.map { QuotaReader.name(minutes: Int(($0 - f) / 60000)) } } ?? "Allowance",
                used: used / allowance * 100, resetsAt: until, detail: "$\(dollars(used)) / $\(dollars(allowance))",
            ))
        }
        return windows
    }

    static func dollars(_ value: Double) -> String { BalanceQuota.decimals(value) }

    /// The credits bought on top of the plan, spent once its allowance is.
    static func balance(_ reply: JSONValue) -> String? {
        QuotaReader.number(reply["purchased"]?["balance_usd"]).map { BalanceQuota.money("$", $0) }
    }
}
