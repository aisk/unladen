// What a Command Code key has left: its plan's windows and credits, or its dollars.

import NIOConcurrencyHelpers
@_spi(Wire) import UnladenCore

struct CommandCodeQuota: QuotaSource {
    init?(host: String) {
        guard host == "api.commandcode.ai" else { return nil }
    }

    static let address = "https://api.commandcode.ai/alpha/billing/credits"
    static let subscriptions = "https://api.commandcode.ai/alpha/billing/subscriptions"

    /// Plans by the start of their id, longest first, with the credits
    /// each gives a month, and whether those are usage-value units (Go,
    /// GOAT, Pro) rather than dollars.
    static let plans: [(id: String, name: String, monthly: Double, units: Bool)] = [
        ("individual-provider", "Provider", 0, false), ("individual-pro-v1", "Pro", 80, true), ("individual-goat", "GOAT", 70, true),
        ("individual-ultra", "Ultra", 300, false), ("individual-max", "Max", 150, false), ("individual-pro", "Pro", 30, true),
        ("individual-go", "Go", 10, true), ("teams-pro", "Teams Pro", 40, false),
    ]

    static func plan(_ id: String?) -> (id: String, name: String, monthly: Double, units: Bool)? {
        let id = (id ?? "").lowercased().replacing("_", with: "-")
        return id.isEmpty ? nil : plans.first { id.hasPrefix($0.id) }
    }

    /// A key's subscription (its plan id and the end of its period), which
    /// the credits reply leaves out for a key: asked at most every ten
    /// minutes, as it can take many seconds.
    private static let seen = NIOLockedValueBox([String: (plan: String?, until: Int64?, at: Int64)]())

    /// The plan's windows and its month of credits, for a plan's key; the
    /// dollars left, for a pay-as-you-go one.
    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        let (status, reply) = try await QuotaReader.get(Self.address, bearer: secret, transport: gateway.transport)
        var planID = reply["credits"]?["planId"]?.stringValue
        var until: Int64?
        if (planID ?? "").isEmpty, !Self.windows(reply, status: status).isEmpty {
            (planID, until) = await Self.subscription(key: secret, transport: gateway.transport)
        }
        try Self.parse(into: &quota, reply, status: status, planID: planID, until: until)
    }

    static func subscription(key: String, transport: any HTTPTransport) async -> (String?, Int64?) {
        let now = LocalDay.nowMilliseconds()
        let kept = seen.withLockedValue { $0[key] }
        if let kept, now - kept.at < 10 * 60 * 1000 { return (kept.plan, kept.until) }
        guard let (status, reply) = try? await QuotaReader.get(subscriptions, bearer: key, transport: transport),
              status == 200, reply["success"]?.boolValue != false
        else { return (kept?.plan, kept?.until) }
        let data = reply["data"]
        let state = data?["status"]?.stringValue
        let id = state == "canceled" || state == "incomplete_expired" ? nil : data?["planId"]?.stringValue
        let until = QuotaReader.milliseconds(data?["currentPeriodEnd"])
        seen.withLockedValue { $0[key] = (id, until, now) }
        return (id, until)
    }

    /// Reads
    ///
    ///     {"credits": {"planId": "individual-goat-monthly", "monthlyCredits": 41.2,
    ///                  "purchasedCredits": 5, "freeCredits": 0},
    ///      "windowLimits": {"limited": true,
    ///        "fiveHour": {"used": 3.1, "cap": 10, "resetAt": 1790000000000},
    ///        "weekly": {"used": 12, "cap": 40, "resetAt": 1790400000000}}}
    ///
    /// A key with windows is a plan's: they show, and the month's credits as
    /// one more: in credits on a plan of usage-value units, the bought and
    /// free dollars beside them; in dollars, all together, on the others.
    /// A key with none is pay as you go: the dollars left show.
    static func parse(into quota: inout AccountQuota, _ reply: JSONValue, status: Int, planID: String?, until: Int64?) throws {
        let windows = windows(reply, status: status)
        guard status == 200 else {
            throw QuotaReader.Failure(description: reply["error"]?["message"]?.stringValue ?? "HTTP \(status)")
        }
        let amounts = ["monthlyCredits", "purchasedCredits", "freeCredits"].map { QuotaReader.number(reply["credits"]?[$0]).map { max($0, 0) } }
        let known = amounts.contains { $0 != nil }
        let monthly = amounts[0] ?? 0
        let left = amounts.compactMap { $0 }.reduce(0, +)
        guard !windows.isEmpty else {
            if known { quota.balance = BalanceQuota.money("$", left) }
            return
        }
        quota.windows = windows
        let plan = plan(planID)
        quota.plan = plan?.name
        guard let plan, plan.monthly > 0, known else { return }
        let resets = until.flatMap { $0 > LocalDay.nowMilliseconds() ? $0 : nil }
        if plan.units {
            let pool = max(plan.monthly, monthly)
            var detail = "\(BalanceQuota.decimals(pool - monthly)) / \(BalanceQuota.decimals(pool)) credits"
            if left - monthly > 0 { detail += " + \(BalanceQuota.money("$", left - monthly)) extra" }
            quota.windows.append(QuotaWindow(name: "Credits", used: min(100, (pool - monthly) / pool * 100), resetsAt: resets, detail: detail))
        } else {
            let pool = max(plan.monthly, monthly) + left - monthly
            quota.windows.append(QuotaWindow(
                name: "Credits", used: min(100, (pool - left) / pool * 100), resetsAt: resets,
                detail: "\(BalanceQuota.money("$", pool - left)) / \(BalanceQuota.money("$", pool))",
            ))
        }
    }

    /// The 5-hour and weekly windows the reply gives a cap.
    static func windows(_ reply: JSONValue, status: Int) -> [QuotaWindow] {
        guard status == 200 else { return [] }
        var windows: [QuotaWindow] = []
        for (key, name) in [("fiveHour", "5 hours"), ("weekly", "7 days")] {
            guard let window = reply["windowLimits"]?[key], let used = QuotaReader.number(window["used"]),
                  let cap = QuotaReader.number(window["cap"]), cap > 0
            else { continue }
            windows.append(QuotaWindow(
                name: name, used: min(max(used / cap * 100, 0), 100), resetsAt: QuotaReader.milliseconds(window["resetAt"]),
            ))
        }
        return windows
    }
}
