import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Testing
@_spi(Wire) import UnladenCore
@testable import UnladenServer

/// What each kind of upstream failure leads to: what the client is told,
/// how often the only key is asked, and what rests for how long and why.
@Suite struct FailureHandlingTests {
    private func outcome(_ upstream: MockUpstream, stream: Bool) async throws -> String {
        let gateway = makeGateway(upstream, keys: ["together": ["k1"]])
        try await makeApp(gateway).test(.router) { client in
            let response = try await client.post("/v1/chat/completions", ClientRequest.chat(model: "x", stream: stream))
            #expect(response.status != .ok)
        }
        let told = gateway.activity.snapshot().recent.last?.status ?? 0
        let health = gateway.health.snapshot()
        let rests = health.cooldowns.map { scope, until in
            let name = switch scope {
            case .key: "key"
            case .endpoint: "endpoint"
            case .model: "model"
            case .keyModel: "model of key"
            }
            let seconds = Int(((until - health.now) / .seconds(1)).rounded())
            return "\(name) \(seconds)s (\(health.reasons[scope] ?? ""))"
        }.sorted()
        return "\(told), asked \(upstream.requests.count), rests \(rests.isEmpty ? "nothing" : rests.joined(separator: " + "))"
            + (health.disabled.isEmpty ? "" : ", disabled")
    }

    @Test(arguments: [
        (400, "bad", [:], "400, asked 1, rests nothing"),
        (400, "invalid_model", [:], "400, asked 1, rests model 300s (400: model unknown)"),
        (400, "Invalid API key", [:], "502, asked 1, rests key 300s (401)"),
        (401, "no", [:], "502, asked 1, rests key 300s (401)"),
        (402, "no", [:], "502, asked 1, rests key 1800s (402)"),
        (403, "no", [:], "502, asked 1, rests key 300s (403)"),
        (403, "disabled for violation of Terms of Service", [:], "502, asked 1, rests key 7200s (403: suspended)"),
        (403, "You've reached your concurrent request limit", [:], "429, asked 3, rests key 120s (429)"),
        (404, "no", [:], "404, asked 1, rests model 300s (404)"),
        (408, "no", [:], "408, asked 1, rests model 10s (408)"),
        (409, "no", [:], "409, asked 1, rests model 10s (409)"),
        (429, "slow down", [:], "429, asked 1, rests key 30s (429)"),
        (429, "slow down", ["retry-after": "5"], "429, asked 3, rests key 5s (429)"),
        (429, "slow down", ["retry-after": "60"], "429, asked 1, rests key 60s (429)"),
        (429, "limit for llama-3.3-70b", [:], "429, asked 1, rests model of key 30s (429)"),
        (429, "too many concurrent requests", [:], "429, asked 3, rests key 120s (429)"),
        (429, "您的限额将在 2099-01-01 00:00:00 重置", [:], "429, asked 1, rests key 2678400s (429: plan limit)"),
        (451, "no", [:], "451, asked 1, rests nothing"),
        (500, "no", [:], "500, asked 3, rests model 40s (500)"),
        (503, "no", ["retry-after": "60"], "503, asked 1, rests model 60s (503)"),
    ] as [(Int, String, [String: String], String)])
    func statuses(_ status: Int, _ message: String, _ headers: [String: String], _ expected: String) async throws {
        var fields = HTTPFields()
        for (name, value) in headers { fields[HTTPField.Name(name)!] = value }
        let sent = fields
        let upstream = MockUpstream { _ in
            reply(status: .init(code: status), headers: sent, #"{"error":{"message":"\#(message)"}}"#)
        }
        #expect(try await outcome(upstream, stream: false) == expected, "\(status) \(message) \(headers)")
    }

    @Test(arguments: [
        ("rate_limit_exceeded", "slow down", "429, asked 1, rests key 30s (rate limited before any content)"),
        ("rate_limit_exceeded", "limit for llama-3.3-70b", "429, asked 1, rests model of key 30s (rate limited before any content)"),
        ("rate_limit_exceeded", "您的限额将在 2099-01-01 00:00:00 重置", "429, asked 1, rests key 2678400s (plan limit before any content)"),
        ("insufficient_quota", "no", "402, asked 1, rests key 1800s (out of credit before any content)"),
        ("overloaded_error", "no", "503, asked 3, rests model 40s (failed before any content)"),
        ("invalid_request_error", "no", "400, asked 1, rests nothing"),
        ("permission_denied", "disabled for violation of Terms of Service", "502, asked 1, rests key 7200s (suspended before any content)"),
        ("rate_limit_exceeded", "too many concurrent requests", "429, asked 3, rests key 120s (rate limited before any content)"),
        ("server_error", "concurrency limit reached", "429, asked 3, rests key 120s (rate limited before any content)"),
        ("server_error", "no", "502, asked 1, rests model 10s (failed before any content)"),
    ])
    func errorsInAStream(_ code: String, _ message: String, _ expected: String) async throws {
        let upstream = MockUpstream { _ in reply("data: {\"error\":{\"message\":\"\(message)\",\"code\":\"\(code)\"}}\n\n") }
        #expect(try await outcome(upstream, stream: true) == expected, "\(code) \(message)")
    }
}
