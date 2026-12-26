// What accounts' plans have left in each of their windows (five hours, a
// week, a month), as the providers report it: Antigravity through Code
// Assist, GLM Coding Plan keys of Zhipu (open.bigmodel.cn) and Z.ai through
// their monitor API, Kimi Code, MiniMax, OpenCode Go, Command Code and
// Ollama Cloud, StepFun Step Plan and Xiaomi MiMo Token Plan keys through
// their usage queries; and what is left to spend on pay-as-you-go accounts
// that tell a key their balance (DeepSeek, Kimi's API, OpenRouter, StepFun,
// ModelScope, AiHubMix, Xiaomi MiMo, and the credits of Command Code and
// Ollama Cloud). A ChatGPT plan used through OpenAI's API reports none:
// OpenAI shows it only on chatgpt.com. Read when the panel asks, at most
// once a minute per account.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import HTTPTypes
import NIOConcurrencyHelpers
@_spi(Wire) import UnladenCore

/// One window of an account's allowance.
struct QuotaWindow: Sendable, Equatable {
    /// "5 hours", "7 days", "MCP calls · month", or a model's id.
    var name: String
    /// The models the window is for, when it is not the whole account's
    /// (Antigravity's "Claude and GPT models").
    var group: String?
    /// 0–100.
    var used: Double
    /// When the window starts again, Unix time in milliseconds.
    var resetsAt: Int64?
    /// A count, when the provider gives one: "12 / 1000".
    var detail: String?

    var json: JSONValue {
        [
            "name": .string(name),
            "group": group.map(JSONValue.string) ?? .null,
            "used": JSONNumber((used * 10).rounded() / 10).map(JSONValue.number) ?? .null,
            "resets_at": resetsAt.map { .number(JSONNumber($0)) } ?? .null,
            "detail": detail.map(JSONValue.string) ?? .null,
        ]
    }
}

/// An account's plan and its windows, or why they cannot be shown.
struct AccountQuota: Sendable, Equatable {
    var provider: String
    var account: String
    var plan: String?
    var windows: [QuotaWindow] = []
    /// What is left to spend, with its currency: "¥110.00".
    var balance: String?
    /// What the balance is made of: "granted ¥10.00 · topped up ¥100.00".
    var balanceDetail: String?
    var error: String?
    /// Where the provider shows what the gateway cannot read.
    var seeAt: String?
    /// Unix time in milliseconds.
    var readAt: Int64

    var json: JSONValue {
        [
            "provider": .string(provider),
            "account": .string(account),
            "plan": plan.map(JSONValue.string) ?? .null,
            "windows": .array(windows.map(\.json)),
            "balance": balance.map(JSONValue.string) ?? .null,
            "balance_detail": balanceDetail.map(JSONValue.string) ?? .null,
            "error": error.map(JSONValue.string) ?? .null,
            "see_at": seeAt.map(JSONValue.string) ?? .null,
            "read_at": .number(JSONNumber(readAt)),
        ]
    }
}

/// One vendor's way of telling what an account has left.
protocol QuotaSource: Sendable {
    /// Fills in what the vendor says of `quota`'s account, whose key is
    /// `secret`. What is thrown shows as the reason it cannot be read.
    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws
}

/// Accounts' allowances, read when asked and kept three minutes: the
/// providers' usage endpoints are rate limited.
final class QuotaReader: Sendable {
    /// 181 seconds, a prime: the reads do not fall in step with anything
    /// else that runs by the minute.
    static let lifetime: Int64 = 181 * 1000
    /// How soon a refresh asked for by hand may read an account again.
    static let refreshGap: Int64 = 10 * 1000
    static let timeout: Duration = .seconds(20)

    private let entries = NIOLockedValueBox([String: AccountQuota]())

    init() {}

    /// Forgets what was read of every account but those of `kept`
    /// (`provider/account`): the configuration changed, and they did not.
    func forget(keeping kept: Set<String> = []) {
        entries.withLockedValue { entries in entries = entries.filter { kept.contains($0.key) } }
    }

    /// The allowance of every account that reports one, in the order of
    /// the providers and their pools; `refresh` reads again what is more
    /// than a few seconds old.
    func read(gateway: Gateway, refresh: Bool) async -> [AccountQuota] {
        let configuration = gateway.configuration
        var accounts: [(provider: String, key: UpstreamKey, source: any QuotaSource)] = []
        for id in configuration.registry.providers.keys.sorted() {
            guard let provider = configuration.registry[id], let pool = configuration.keyPools[id] else { continue }
            for key in pool.keys {
                if let source = Self.source(of: provider, key: key) { accounts.append((id, key, source)) }
            }
        }
        let now = LocalDay.nowMilliseconds()
        let maxAge = refresh ? Self.refreshGap : Self.lifetime
        return await withTaskGroup(of: (Int, AccountQuota).self) { group in
            for (index, account) in accounts.enumerated() {
                let cacheKey = account.provider + "/" + account.key.name
                if let kept = entries.withLockedValue({ $0[cacheKey] }), now - kept.readAt < maxAge {
                    group.addTask { (index, kept) }
                    continue
                }
                group.addTask {
                    var quota = AccountQuota(provider: account.provider, account: account.key.name, readAt: LocalDay.nowMilliseconds())
                    do {
                        try await account.source.read(into: &quota, secret: account.key.secret, gateway: gateway)
                    } catch {
                        quota.error = "\(error)"
                    }
                    self.entries.withLockedValue { $0[cacheKey] = quota }
                    return (index, quota)
                }
            }
            var results = [AccountQuota?](repeating: nil, count: accounts.count)
            for await (index, quota) in group { results[index] = quota }
            // A key with no plan, on endpoints not the plan's, shows nothing.
            return results.compactMap { $0 }.filter { !$0.windows.isEmpty || $0.balance != nil || $0.error != nil }
        }
    }

    /// Where the allowance of `key` is read; `nil` when its provider tells
    /// none.
    static func source(of provider: Provider, key: UpstreamKey) -> (any QuotaSource)? {
        switch key.signIn {
        case .antigravity: return AntigravityQuota()
        case .chatgpt: return ChatGPTQuota()
        case nil: break
        }
        guard !key.secret.isEmpty else { return nil }
        let bases = provider.endpoints.map(\.baseURL)
        for base in bases {
            let host = host(of: base)
            if let source: any QuotaSource = GLMQuota(host: host, bases: bases) ?? KimiCodeQuota(host: host, base: base)
                ?? MiniMaxQuota(host: host) ?? OpenCodeGoQuota(host: host, base: base) ?? CommandCodeQuota(host: host)
                ?? OllamaCloudQuota(host: host) ?? StepPlanQuota(host: host, bases: bases) ?? MiMoQuota(host: host)
                ?? BalanceQuota.Source.of(host: host)
            {
                return source
            }
        }
        return nil
    }

    /// `GET` of an address, with `bearer` as the key or, when `nil`, `key`
    /// bare, and `headers`: the reply's status and its JSON.
    static func get(
        _ address: String, bearer: String? = nil, key: String? = nil, headers: [String: String] = [:], transport: any HTTPTransport,
    ) async throws -> (Int, JSONValue) {
        guard let url = BaseURL(address) else { throw Failure(description: "not an address: \(address)") }
        var request = HTTPRequest(method: .get, scheme: url.scheme, authority: url.authority, path: url.path.isEmpty ? "/" : url.path)
        request.headerFields[.authorization] = bearer.map { "Bearer " + $0 } ?? key
        request.headerFields[.accept] = "application/json"
        for (name, value) in headers {
            if let field = HTTPField.Name(name) { request.headerFields[field] = value }
        }
        let sent = request
        let (status, bytes) = try await within(timeout) {
            let response = try await transport.send(sent, body: nil)
            return (response.status.code, try await response.body.collect(upTo: 1 << 20))
        }
        return (status, (try? JSONValue(parsing: bytes)) ?? .null)
    }

    /// `address` up to and including the first `part` in it.
    static func prefix(of address: String, through part: String) -> String? {
        var index = address.startIndex
        while index < address.endIndex {
            if address[index...].hasPrefix(part) { return String(address[..<address.index(index, offsetBy: part.count)]) }
            index = address.index(after: index)
        }
        return nil
    }

    /// A window's name by its length in minutes: "5 hours", "7 days",
    /// "Month".
    static func name(minutes: Int) -> String {
        switch minutes {
        case 28 * 1440...31 * 1440: "Month"
        case 1440: "Day"
        case let m where m > 1440 && m % 1440 == 0: "\(m / 1440) days"
        case let m where m >= 60 && m % 60 == 0: "\(m / 60) hours"
        case let m where m > 0: "\(m) minutes"
        default: "Allowance"
        }
    }

    /// A number given as a number or as text.
    static func number(_ value: JSONValue?) -> Double? {
        if let n = value?.numberValue { return n.double }
        return value?.stringValue.flatMap { Double($0.filter { $0 != " " }) }
    }

    /// A time given as RFC 3339 text or as Unix seconds or milliseconds.
    static func milliseconds(_ value: JSONValue?) -> Int64? {
        if let text = value?.stringValue { return milliseconds(rfc3339: text) }
        guard let n = value?.numberValue?.double, n > 0 else { return nil }
        return Int64(n > 1e11 ? n : n * 1000)
    }

    /// The host of an address: `https://api.z.ai/api/v1` → `api.z.ai`.
    static func host(of address: String) -> String {
        let parts = address.split(separator: "://", maxSplits: 1, omittingEmptySubsequences: false)
        let rest = parts.count == 2 ? parts[1] : Substring(address)
        let end = rest.firstIndex { $0 == "/" || $0 == ":" || $0 == "?" } ?? rest.endIndex
        return rest[..<end].lowercased()
    }

    /// An RFC 3339 time, in Unix milliseconds.
    static func milliseconds(rfc3339 text: String?) -> Int64? {
        guard let text else { return nil }
        let styles = [Date.ISO8601FormatStyle(includingFractionalSeconds: true), Date.ISO8601FormatStyle()]
        for style in styles {
            if let date = try? style.parse(text) { return Int64((date.timeIntervalSince1970 * 1000).rounded()) }
        }
        return nil
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }
}
