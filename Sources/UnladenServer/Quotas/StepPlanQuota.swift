// What a StepFun Step Plan has left: its credits, and the balance it spends past them.

@_spi(Wire) import UnladenCore

struct StepPlanQuota: QuotaSource {
    private var host: String
    private var balance: BalanceQuota.Source

    init?(host: String, bases: [String]) {
        guard let balance = BalanceQuota.Source.of(host: host), case .stepFun = balance,
              bases.contains(where: { $0.contains("/step_plan") })
        else { return nil }
        self.host = host
        self.balance = balance
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        do {
            let (status, reply) = try await QuotaReader.get(
                "https://\(host)/step_plan/v1/usage", bearer: secret, transport: gateway.transport,
            )
            (quota.plan, quota.windows) = try Self.parse(reply, status: status)
            if quota.windows.isEmpty { quota.error = "This key has no Step Plan." }
        } catch {
            quota.error = "\(error)"
        }
        // The balance shows whatever became of the plan.
        if let (status, reply) = try? await QuotaReader.get(balance.address, bearer: secret, transport: gateway.transport),
           let read = try? balance.parse(reply, status: status) {
            quota.balance = read.balance
        }
    }

    /// Reads `GET /step_plan/v1/usage`:
    ///
    ///     {"plan": {"state": "known", "family": "token", "name": "Token-Plus-月付",
    ///        "subscription": {"id": "123456", "expires_at_ms": 1769875200000}},
    ///      "quota": {"state": "known", "allowed": true, "reason": null, "windows": [],
    ///        "credit_buckets": [{"type": "subscription", "total": "1600000000", "remaining": "983000000",
    ///          "used_percent": 38.5625, "resets_at_ms": null, "expires_at_ms": 1769875200000}]}}
    ///
    /// The buckets (the plan's month and any refill packs) are spent
    /// together, so they are one window; it starts again when the plan's
    /// bucket resets, or else when the subscription ends. With calls not
    /// `allowed` the plan is spent, whatever the buckets say. An account
    /// with no plan running has no windows.
    static func parse(_ reply: JSONValue, status: Int) throws -> (plan: String?, windows: [QuotaWindow]) {
        guard status == 200, let quota = reply["quota"], quota.objectValue != nil else {
            throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? (status == 200 ? "no plan in the reply" : "HTTP \(status)"))
        }
        var total = 0.0, left = 0.0, read = false
        var reset: Int64?
        for bucket in quota["credit_buckets"]?.arrayValue ?? [] {
            var all = QuotaReader.number(bucket["total"]), rest = QuotaReader.number(bucket["remaining"])
            if all == nil || rest == nil {
                // A bucket told as a share alone.
                guard let used = QuotaReader.number(bucket["used_percent"]) else { continue }
                (all, rest) = (100, 100 - min(max(used, 0), 100))
            }
            guard let all, let rest else { continue }
            read = true
            total += all
            left += min(max(rest, 0), all)
            if let at = QuotaReader.milliseconds(bucket["resets_at_ms"]), bucket["type"]?.stringValue == "subscription" || reset == nil {
                reset = at
            }
        }
        var windows: [QuotaWindow] = []
        if read {
            var window = QuotaWindow(
                name: "Credits", used: total > 0 ? (total - left) / total * 100 : 100,
                resetsAt: reset ?? QuotaReader.milliseconds(reply["plan"]?["subscription"]?["expires_at_ms"]),
            )
            if quota["allowed"]?.boolValue == false { window.used = 100 }
            window.detail = "\(StepPlanQuota.count(total - left)) / \(StepPlanQuota.count(total)) credits"
            windows.append(window)
        }
        let name = reply["plan"]?["name"]?.stringValue.map { $0.split(separator: " ").joined(separator: " ") }
        return (name?.isEmpty == false ? name : nil, windows)
    }

    /// A count of credits, short: 983000000 → "983M".
    static func count(_ value: Double) -> String {
        for (size, unit) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where value >= size {
            let scaled = (value / size * 10).rounded() / 10
            return (scaled == scaled.rounded() ? "\(Int(scaled))" : "\(scaled)") + unit
        }
        return "\(Int(value.rounded()))"
    }
}
