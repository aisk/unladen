// What a Zhipu (open.bigmodel.cn) or Z.ai key has left of its GLM Coding Plan.

@_spi(Wire) import UnladenCore

struct GLMQuota: QuotaSource {
    private var host: String
    /// The endpoints are the Coding Plan's, so a key without a plan is
    /// worth saying so.
    private var coding: Bool

    init?(host: String, bases: [String]) {
        guard ["open.bigmodel.cn", "api.z.ai"].contains(host) else { return nil }
        self.host = host
        coding = bases.contains { $0.contains("/coding") }
    }

    /// Both addresses take the bare key as the authorization.
    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        do {
            let (status, reply) = try await QuotaReader.get(
                "https://\(host)/api/monitor/usage/quota/limit", key: secret, transport: gateway.transport,
            )
            (quota.plan, quota.windows) = try Self.parse(reply, status: status)
        } catch is QuotaReader.Failure where !coding {
            // Off the coding endpoints, a key without a plan shows nothing;
            // one that cannot be read still says why.
            return
        }
        guard !quota.windows.isEmpty else {
            if coding { quota.error = "This key has no Coding Plan." }
            return
        }
        // Z.ai sells no booster packs.
        if host == "open.bigmodel.cn",
           let (_, reply) = try? await QuotaReader.get("https://\(host)\(Self.boosterPath)", key: secret, transport: gateway.transport),
           let pack = Self.booster(reply) {
            quota.windows.append(pack)
        }
    }

    /// Reads
    ///
    ///     {"success": true, "data": {"level": "pro", "limits": [
    ///       {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 12, "nextResetTime": 1794238216261},
    ///       {"type": "TOKENS_LIMIT", "unit": 6, "number": 1, "percentage": 27, "nextResetTime": …},
    ///       {"type": "TIME_LIMIT", "unit": 5, "number": 1, "usage": 1000, "currentValue": 0, "percentage": 0, …}]}}
    ///
    /// Unit 3 is hours, 6 weeks and 5 months. `TIME_LIMIT` counts the
    /// month's MCP tool calls (search, web reader), not the models.
    static func parse(_ reply: JSONValue, status: Int) throws -> (plan: String?, windows: [QuotaWindow]) {
        let message = reply["msg"]?.stringValue ?? reply["error"]?["message"]?.stringValue
        guard status == 200 else { throw QuotaReader.Failure(description: message ?? "HTTP \(status)") }
        guard reply["success"]?.boolValue != false, let data = reply["data"], data.objectValue != nil else {
            throw QuotaReader.Failure(description: message ?? "no plan in the reply")
        }
        var windows: [QuotaWindow] = []
        for limit in data["limits"]?.arrayValue ?? [] {
            let number = limit["number"]?.numberValue?.int ?? 0
            let unit = limit["unit"]?.numberValue?.int
            var window = QuotaWindow(
                name: "Allowance", used: min(max(limit["percentage"]?.numberValue?.double ?? 0, 0), 100),
                resetsAt: limit["nextResetTime"]?.numberValue?.int.map(Int64.init),
            )
            if limit["type"]?.stringValue?.uppercased() == "TIME_LIMIT" {
                window.name = "MCP calls · month"
                if let total = limit["usage"]?.numberValue?.int {
                    window.detail = "\(limit["currentValue"]?.numberValue?.int ?? 0) / \(total)"
                }
            } else {
                switch unit {
                case 3: window.name = "\(number > 0 ? number : 5) hours"
                case 6: window.name = "\(7 * max(number, 1)) days"
                case 5: window.name = number > 1 ? "\(number) months" : "Month"
                default: break
                }
            }
            windows.append(window)
        }
        let plan = data["level"]?.stringValue.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return (plan, windows)
    }

    /// Where bigmodel.cn's console reads a Coding Plan's booster packs
    /// (加油包), with the bare key as the authorization.
    static let boosterPath = "/api/biz/boosterPack/usage/remaining"

    /// Reads
    ///
    ///     {"code": 200, "data": {"remainingPercent": 85.5, "totalMagnitude": 30000,
    ///       "totalBalance": 25650, "unusedPackCount": 1}, "success": true}
    ///
    /// The packs' credits are spent once the plan's five hours or week is
    /// used up. No `remainingPercent` is no packs: `nil`.
    static func booster(_ reply: JSONValue) -> QuotaWindow? {
        guard let data = reply["data"], let left = QuotaReader.number(data["remainingPercent"]) else { return nil }
        var window = QuotaWindow(name: "Booster pack", used: min(max(100 - left, 0), 100))
        if let total = QuotaReader.number(data["totalMagnitude"]), total > 0 {
            let balance = QuotaReader.number(data["totalBalance"]) ?? (total * left / 100).rounded()
            window.detail = "\(Int(max(total - max(balance, 0), 0))) / \(Int(total)) credits"
        }
        return window
    }
}
