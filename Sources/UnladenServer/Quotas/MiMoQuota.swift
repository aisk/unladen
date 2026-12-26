// What a Xiaomi MiMo Token Plan has left.

@_spi(Wire) import UnladenCore

struct MiMoQuota: QuotaSource {
    /// The plan's region.
    private var host: String

    init?(host: String) {
        guard host.hasPrefix("token-plan-"), host.hasSuffix(".xiaomimimo.com") else { return nil }
        self.host = host
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        let (status, reply) = try await QuotaReader.get(
            "https://\(host)/v1/platform/token_plan", bearer: secret, transport: gateway.transport,
        )
        (quota.plan, quota.windows) = try Self.parse(reply, status: status)
    }

    /// Reads a Token Plan's `GET /v1/platform/token_plan`:
    ///
    ///     {"plan_code": "pro", "period": {"start_at": "2026-12-01 00:00:00", "end_at": "2027-01-01 00:00:00"},
    ///      "quota": {"total_credits": 1000000, "used_credits": 250000}}
    ///
    /// The period's times are UTC.
    static func parse(_ reply: JSONValue, status: Int) throws -> (plan: String?, windows: [QuotaWindow]) {
        guard status == 200 else { throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? "HTTP \(status)") }
        guard let total = QuotaReader.number(reply["quota"]?["total_credits"]), total > 0,
              let spent = QuotaReader.number(reply["quota"]?["used_credits"]) else {
            throw QuotaReader.Failure(description: BalanceQuota.message(reply) ?? "no plan in the reply")
        }
        let used = max(spent, 0)
        let end = reply["period"]?["end_at"]?.stringValue
        let window = QuotaWindow(
            name: "Credits", used: min(used / total * 100, 100),
            resetsAt: end.flatMap { QuotaReader.milliseconds(rfc3339: $0.split(separator: " ").joined(separator: "T") + "Z") },
            detail: "\(StepPlanQuota.count(used)) / \(StepPlanQuota.count(total)) credits",
        )
        return (reply["plan_code"]?.stringValue, [window])
    }
}
