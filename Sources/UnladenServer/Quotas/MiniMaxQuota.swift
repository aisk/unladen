// What a MiniMax Token Plan has left.

@_spi(Wire) import UnladenCore

struct MiniMaxQuota: QuotaSource {
    private var host: String

    init?(host: String) {
        guard ["api.minimax.io", "api.minimaxi.com", "api.minimax.cn"].contains(host) else { return nil }
        self.host = host
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        do {
            let (status, reply) = try await QuotaReader.get(
                "https://\(host)/v1/token_plan/remains", bearer: secret, transport: gateway.transport,
            )
            quota.windows = try Self.parse(reply, status: status)
        } catch is QuotaReader.Failure {
            // A pay-as-you-go key, told it has no plan, shows nothing.
        }
    }

    /// Reads `/v1/token_plan/remains`:
    ///
    ///     {"model_remains": [{"model_name": "general", "start_time": …, "end_time": …,
    ///        "current_interval_remaining_percent": 88, "current_interval_status": 1,
    ///        "weekly_start_time": …, "weekly_end_time": …, "current_weekly_remaining_percent": 95, …}],
    ///      "base_resp": {"status_code": 0, "status_msg": "success"}}
    ///
    /// Each bucket has a short window and a week; status 2 is used up, 3
    /// unlimited (or not in the plan). Buckets other than `general` (video,
    /// speech…) are counted in items: `…_total_count` and `…_usage_count`,
    /// the latter seen holding either what is used or what remains, taken
    /// as whichever the percentage agrees with.
    static func parse(_ reply: JSONValue, status: Int) throws -> [QuotaWindow] {
        guard status == 200, let base = reply["base_resp"] else { throw QuotaReader.Failure(description: "HTTP \(status)") }
        guard base["status_code"]?.numberValue?.int ?? 0 == 0 else {
            throw QuotaReader.Failure(description: base["status_msg"]?.stringValue ?? "refused")
        }
        var windows: [QuotaWindow] = []
        for bucket in reply["model_remains"]?.arrayValue ?? [] {
            let model = bucket["model_name"]?.stringValue?.filter { $0 != " " } ?? ""
            guard !model.isEmpty else { continue }
            for (prefix, weekly) in [("current_interval", false), ("current_weekly", true)] {
                let state = bucket[prefix + "_status"]?.numberValue?.int ?? 0
                let left = QuotaReader.number(bucket[prefix + "_remaining_percent"])
                if state == 3 || left == nil && state != 2 { continue }
                let start = QuotaReader.milliseconds(bucket[weekly ? "weekly_start_time" : "start_time"])
                let end = QuotaReader.milliseconds(bucket[weekly ? "weekly_end_time" : "end_time"])
                var window = QuotaWindow(
                    name: weekly ? "7 days" : start.flatMap { s in end.map { QuotaReader.name(minutes: Int(($0 - s) / 60000)) } } ?? "Allowance",
                    used: state == 2 ? 100 : min(max(100 - (left ?? 0), 0), 100), resetsAt: end,
                )
                if model.lowercased() != "general" { window.group = model.prefix(1).uppercased() + model.dropFirst() }
                if let total = QuotaReader.number(bucket[prefix + "_total_count"]), total > 0,
                   let count = QuotaReader.number(bucket[prefix + "_usage_count"]), count >= 0, count <= total, let left {
                    let asUsed = abs((total - count) / total * 100 - left), asLeft = abs(count / total * 100 - left)
                    if min(asUsed, asLeft) <= 1 {
                        let used = state == 2 ? total : asUsed < asLeft ? count : total - count
                        window.detail = "\(Int(used)) / \(Int(total))"
                    }
                }
                windows.append(window)
            }
        }
        return windows
    }
}
