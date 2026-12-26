// What an Antigravity account has left, through Code Assist.

@_spi(Wire) import UnladenCore

struct AntigravityQuota: QuotaSource {
    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        let credentials = gateway.signIns.credentials(provider: quota.provider, account: quota.account)
        quota.plan = credentials?.plan
        let token = try await gateway.signIns.token(provider: quota.provider, account: quota.account, transport: gateway.transport)
        quota.windows = try await Self.windows(token: token, project: credentials?.project ?? "", transport: gateway.transport)
    }

    /// The windows of the model groups that share an allowance
    /// (`retrieveUserQuotaSummary`: a five-hour and a weekly window each),
    /// then, for the models no group covers, one window per family: its
    /// models' tightest (`fetchAvailableModels`' `quotaInfo`).
    static func windows(token: String, project: String, transport: any HTTPTransport) async throws -> [QuotaWindow] {
        let body: JSONValue = ["project": .string(project)]
        async let summary = try? CodeAssist.call("retrieveUserQuotaSummary", body: body, token: token, transport: transport)
        let models = try await CodeAssist.call("fetchAvailableModels", body: body, token: token, transport: transport)
        return combined(summary: await summary, models: models)
    }

    static func combined(summary: JSONValue?, models: JSONValue) -> [QuotaWindow] {
        var windows: [QuotaWindow] = []
        var covered: [String] = []
        for group in summary?["groups"]?.arrayValue ?? [] {
            guard let name = group["displayName"]?.stringValue, !name.isEmpty else { continue }
            var any = false
            for bucket in group["buckets"]?.arrayValue ?? [] where bucket["disabled"]?.boolValue != true {
                let window = switch bucket["window"]?.stringValue?.lowercased() {
                case "5h": "5 hours"
                case "weekly": "7 days"
                default: bucket["displayName"]?.stringValue ?? bucket["window"]?.stringValue ?? bucket["bucketId"]?.stringValue ?? ""
                }
                guard !window.isEmpty else { continue }
                windows.append(QuotaWindow(
                    name: window, group: name, used: used(remaining: bucket["remainingFraction"]),
                    resetsAt: QuotaReader.milliseconds(rfc3339: bucket["resetTime"]?.stringValue),
                ))
                any = true
            }
            if any { covered.append((name + " " + (group["description"]?.stringValue ?? "")).lowercased()) }
        }

        // The rest, by family, in Antigravity's order.
        var families: [String] = []
        var members: [String: [(id: String, used: Double, resetsAt: Int64?)]] = [:]
        for id in CodeAssist.modelIDs(models) {
            guard let info = models["models"]?[id]?["quotaInfo"], info.objectValue != nil else { continue }
            let family = String(id.prefix { $0 != "-" }).lowercased()
            if covered.contains(where: { $0.contains(family) }) { continue }
            if members[family] == nil { families.append(family) }
            members[family, default: []].append(
                (id, used(remaining: info["remainingFraction"]), QuotaReader.milliseconds(rfc3339: info["resetTime"]?.stringValue)),
            )
        }
        for family in families {
            let list = members[family] ?? []
            guard let tightest = list.max(by: { $0.used < $1.used }) else { continue }
            let same = list.count > 1 && list.allSatisfy { $0.used == tightest.used }
            let familyName = family == "gpt" ? "GPT" : family.prefix(1).uppercased() + family.dropFirst()
            windows.append(QuotaWindow(
                name: same ? "\(list.count) models" : tightest.id,
                group: familyName + " models",
                used: tightest.used, resetsAt: tightest.resetsAt,
            ))
        }
        return windows
    }

    /// A fraction left (0–1) as a share used; none said is none left.
    static func used(remaining: JSONValue?) -> Double {
        guard let fraction = remaining?.numberValue?.double else { return 100 }
        return min(max((1 - fraction) * 100, 0), 100)
    }
}
