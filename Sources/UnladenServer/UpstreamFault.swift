// What an upstream's failure is about: read once, from a status and body or
// from an error in a stream, and then acted on in one place.

@_spi(Wire) import UnladenCore

struct UpstreamFault: Sendable {
    enum Kind: Sendable, Equatable {
        /// The key was refused.
        case keyRefused
        case outOfCredit
        /// A 403 that does not say more.
        case forbidden
        /// The account is disabled for breaking the terms of service.
        case suspended
        case rateLimited
        /// Too many requests at once, which passes when one of them ends.
        case tooManyAtOnce
        /// A plan used up, and how long until it starts again.
        case planSpent(Duration)
        /// The model is not known there, or not to this key.
        case modelUnknown
        /// A server error, a timeout, a broken reply.
        case failed
        /// Refused on legal grounds, which another vendor may not share.
        case declined
        /// The request's fault: no other candidate would take it.
        case request
    }

    var kind: Kind
    /// The status it stands for, which is not always the one sent.
    var status: Int
    /// What is noted beside a rest it causes.
    var reason: String
    /// How long the upstream asks to wait.
    var wait: Duration?
    /// Trying the same candidate again shortly may work.
    var mayPass: Bool
    /// What the upstream said.
    private var text: [UInt8]

    /// Whether the next candidate is tried.
    var movesOn: Bool { kind != .request }

    // MARK: Reading

    /// Rate limits, server errors, timeouts, key problems and a model the
    /// key cannot reach (another key may work) move on; other 4xx are the
    /// request's fault.
    init(_ http: UpstreamHTTPError) {
        let sent = http.status.code
        let tooMany = [403, 429].contains(sent) && Self.saysTooManyAtOnce(http.body)
        status = Self.saysKeyRefused(http) ? 401 : sent == 403 && tooMany ? 429 : sent
        reason = "\(status)"
        text = http.body
        // A rate limit's reset headers say when it lifts; other errors
        // carry them too, about limits that are not the matter.
        wait = status == 429 ? HealthStore.retryAfter(http.headerFields) : HealthStore.retryAfter(http.retryAfter)
        mayPass = status >= 500 || status == 429 && (wait != nil || tooMany)
        switch status {
        case 401: kind = .keyRefused
        case 402: kind = .outOfCredit
        case 403 where Self.saysSuspended(http.body):
            kind = .suspended
            reason = "403: suspended"
        case 403: kind = .forbidden
        case 404: kind = .modelUnknown
        case 400 where Self.saysModelUnknown(http.body):
            kind = .modelUnknown
            reason = "400: model unknown"
        case 429:
            if let reset = HealthStore.planReset(http.body) {
                kind = .planSpent(reset)
                reason = "429: plan limit"
            } else {
                kind = tooMany ? .tooManyAtOnce : .rateLimited
            }
        case 451: kind = .declined
        case 408, 409, 425, 500..<600: kind = .failed
        default: kind = .request
        }
    }

    /// An error a stream carried before any content, told by its code and
    /// type: upstreams that answer 200 and then fail in the stream
    /// (`response.failed`, an `error` event) say there what a status would
    /// have said.
    init(_ error: WireStreamError) {
        let names = [error.code, error.type].compactMap { $0?.lowercased() }
        func any(_ values: Set<String>) -> Bool { names.contains(where: values.contains) }
        text = Array(Self.message(of: error).utf8)
        mayPass = false
        if any(["insufficient_quota", "billing_error", "billing_not_active", "402"]) {
            (kind, status, reason) = (.outOfCredit, 402, "out of credit before any content")
        } else if any(["rate_limit_exceeded", "rate_limit_error", "resource_exhausted", "429"]) {
            (kind, status, reason) = (.rateLimited, 429, "rate limited before any content")
        } else if any(["server_is_overloaded", "overloaded_error", "overloaded", "slow_down", "unavailable", "503", "529"]) {
            (kind, status, reason) = (.failed, 503, "failed before any content")
            mayPass = true
        } else if any(["context_length_exceeded", "invalid_request_error", "invalid_prompt", "invalid_argument", "400"]) {
            (kind, status, reason) = (.request, 400, "")
        } else {
            (kind, status, reason) = (.failed, 502, "failed before any content")
        }
        if kind == .outOfCredit || kind == .rateLimited, let reset = error.raw.flatMap({ HealthStore.planReset($0.encoded()) }) {
            (kind, reason) = (.planSpent(reset), "plan limit before any content")
        }
        // Told in words, whatever the code.
        guard kind == .rateLimited || kind == .failed else { return }
        if Self.saysSuspended(text) {
            // A 502: it is the gateway's account, not the client's.
            (kind, status, reason, mayPass) = (.suspended, 502, "suspended before any content", false)
        } else if Self.saysTooManyAtOnce(text) {
            (kind, status, reason, mayPass) = (.tooManyAtOnce, 429, "rate limited before any content", true)
        }
    }

    /// A stream that broke off or ended before any content.
    init(brokenStream message: String) {
        (kind, status, reason, text) = (.failed, 502, "failed before any content", Array(message.utf8))
        mayPass = false
    }

    /// A stream error's message with its code, which is what tells a rate
    /// limit or a context overflow when the message words it another way.
    static func message(of error: WireStreamError) -> String {
        guard let code = error.code ?? error.type, !code.isEmpty, !error.message.lowercased().contains(code.lowercased()) else {
            return error.message
        }
        return "\(error.message) (\(code))"
    }

    // MARK: Acting

    /// Rests what the fault is about: the key (refused, out of credit,
    /// suspended, rate limited), the model through the key (a rate limit
    /// that names the model), or the model at its address. True when it
    /// disables the key.
    func rest(_ candidate: Candidate, in health: HealthStore) -> Bool {
        let key = candidate.keyScope ?? candidate.modelScope
        var disabled = false
        switch kind {
        case .keyRefused:
            if let scope = candidate.keyScope { disabled = health.recordUnauthorized(scope) }
            health.recordFailure(key, base: HealthStore.maxCooldown, reason: reason)
        case .outOfCredit:
            health.recordFailure(key, base: HealthStore.paymentCooldown, reason: reason)
        case .forbidden:
            health.recordFailure(key, base: HealthStore.maxCooldown, reason: reason)
        case .suspended:
            let base = candidate.signIn == .antigravity ? HealthStore.disabledCooldown : HealthStore.suspendedCooldown
            health.recordFailure(key, base: base, reason: reason)
        case .planSpent(let reset):
            health.recordFailure(
                key, base: HealthStore.rateLimitCooldown, retryAfter: reset, longest: HealthStore.longestPlanRest, reason: reason,
            )
        case .rateLimited, .tooManyAtOnce:
            let scope = Self.names(text, model: candidate.target.model) ? candidate.keyModelScope ?? key : key
            health.recordFailure(scope, base: HealthStore.rateLimitCooldown, retryAfter: wait, reason: reason)
        case .modelUnknown:
            health.recordFailure(candidate.modelScope, base: HealthStore.maxCooldown, reason: reason)
        case .failed:
            health.recordFailure(candidate.modelScope, base: HealthStore.failureCooldown, retryAfter: wait, reason: reason)
        // The request was refused, not the key or the model.
        case .declined, .request:
            break
        }
        return disabled
    }

    // MARK: Words

    /// Whether a refusal is of too many requests at once ("You've reached
    /// your concurrent request limit. Please wait for your ongoing requests
    /// to finish", a 403 from Kimi Code), which passes when one of them
    /// ends, and not of a plan that is spent.
    static func saysTooManyAtOnce(_ body: [UInt8]) -> Bool {
        guard HealthStore.planReset(body) == nil else { return false }
        let text = String(decoding: body, as: UTF8.self).lowercased()
        func says(_ phrases: [String]) -> Bool { phrases.contains(where: text.contains) }
        return says(["concurrent request", "concurrency limit", "too many concurrent", "并发"])
            && !says(["quota", "usage limit", "balance", "billing", "daily", "weekly", "monthly", "额度", "余额", "套餐"])
    }

    /// Whether a 400 or 422 says the API key was refused, as Google's
    /// Gemini API does ("API key not valid. Please pass a valid API key.",
    /// `API_KEY_INVALID`). The words count at the start of the message:
    /// further on they may be about something the request named.
    static func saysKeyRefused(_ http: UpstreamHTTPError) -> Bool {
        guard [400, 422].contains(http.status.code), let reply = try? JSONValue(parsing: http.body) else { return false }
        // Google's OpenAI-compatible API wraps the error in a list.
        let error = (reply.arrayValue?.first ?? reply)["error"]
        let reasons = (error?["details"]?.arrayValue ?? []).map { $0["reason"] } + [error?["code"], error?["type"]]
        if reasons.contains(where: { ["API_KEY_INVALID", "invalid_api_key"].contains($0?.stringValue) }) { return true }
        let message = (error?["message"]?.stringValue ?? error?.stringValue ?? "").lowercased()
        return [
            "api key not valid", "api key not found", "api key expired", "api key is invalid", "invalid api key", "incorrect api key",
        ].contains { message.hasPrefix($0) }
    }

    /// Whether a 400 says the upstream does not know the model (a relay's
    /// `"code":"invalid_model"` when the request lands on a channel without
    /// it): like a 404, another candidate may serve it.
    static func saysModelUnknown(_ body: [UInt8]) -> Bool {
        String(decoding: body, as: UTF8.self).contains("invalid_model")
    }

    /// Whether an error body says the account is disabled or suspended for
    /// breaking the terms of service ("This service has been disabled in
    /// this account for violation of Terms of Service").
    static func saysSuspended(_ body: [UInt8]) -> Bool {
        let text = String(decoding: body, as: UTF8.self).lowercased()
        guard text.contains("disabled") || text.contains("suspended") else { return false }
        return text.contains("terms of service") || text.contains("terms of use")
    }

    /// Whether an error body names `model` as a word of its own: providers
    /// that count rate limits per model say which ("Rate limit reached for
    /// model `llama-3.3-70b-versatile` … tokens per day", "… for gpt-4o in
    /// organization …", "Quota exceeded for metric … model: gemini-2.5-pro").
    static func names(_ body: [UInt8], model: String) -> Bool {
        let model = Array(model.lowercased().utf8)
        guard !model.isEmpty else { return false }
        let text = Array(String(decoding: body, as: UTF8.self).lowercased().utf8)
        func isAlphanumeric(_ index: Int) -> Bool {
            guard text.indices.contains(index) else { return false }
            return (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(text[index]) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text[index])
        }
        // Part of the same id: letters, digits, `-`, `_`, and a dot that
        // more of the id follows (not a sentence's end).
        func continuesID(_ index: Int) -> Bool {
            guard text.indices.contains(index) else { return false }
            switch text[index] {
            case UInt8(ascii: "-"), UInt8(ascii: "_"): return true
            case UInt8(ascii: "."): return isAlphanumeric(index + 1)
            default: return isAlphanumeric(index)
            }
        }
        var start = 0
        while start + model.count <= text.count {
            if text[start..<start + model.count].elementsEqual(model), !continuesID(start - 1), !continuesID(start + model.count) {
                return true
            }
            start += 1
        }
        return false
    }
}
