// What an OpenCode Go key has left.

@_spi(Wire) import UnladenCore

struct OpenCodeGoQuota: QuotaSource {
    init?(host: String, base: String) {
        guard host == "opencode.ai", base.contains("/go/") else { return nil }
    }

    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        // OpenCode's gateway refuses a request that names no conversation.
        let (status, reply) = try await QuotaReader.get(
            Self.address, bearer: secret, headers: ["x-opencode-session": Self.session()], transport: gateway.transport,
        )
        quota.windows = try Self.parse(reply, status: status)
    }

    static let address = "https://opencode.ai/inference/go/v1/usage"

    /// A session of its own for the read, which is no conversation's.
    static func session() -> String {
        "unladen-usage-" + String(UInt64.random(in: 0...UInt64.max), radix: 16)
    }

    /// Reads
    ///
    ///     {"usage": {"rolling": {"status": "ok", "percent": 37, "resetsAt": "2026-08-26T14:12:03.000Z"},
    ///                "weekly": {…}, "monthly": {"status": "rate-limited", "percent": 100, …}}}
    ///
    /// A window at 0% gives now plus its length as `resetsAt`, a time
    /// nothing happens at, so it is left out.
    static func parse(_ reply: JSONValue, status: Int) throws -> [QuotaWindow] {
        guard status == 200 else {
            throw QuotaReader.Failure(description: reply["error"]?["message"]?.stringValue ?? "HTTP \(status)")
        }
        var windows: [QuotaWindow] = []
        for (key, name) in [("rolling", "5 hours"), ("weekly", "7 days"), ("monthly", "Month")] {
            guard let window = reply["usage"]?[key], let percent = QuotaReader.number(window["percent"]) else { continue }
            let used = min(max(percent, 0), 100)
            windows.append(QuotaWindow(
                name: name, used: used, resetsAt: used > 0 ? QuotaReader.milliseconds(window["resetsAt"]) : nil,
            ))
        }
        guard !windows.isEmpty else { throw QuotaReader.Failure(description: "no usage in the reply") }
        return windows
    }
}
