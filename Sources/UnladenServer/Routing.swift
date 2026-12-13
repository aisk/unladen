// Candidates, routing strategy and health.
//
// A request is routed to an ordered candidate list (model × key); the
// fallback loop only tries candidates in that order. A `RoutingStrategy`
// orders them from the request context and each candidate's health. A
// name routes to a list of models tried in order; each model's provider's
// key pool supplies its candidates.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import HTTPTypes
import NIOConcurrencyHelpers
@_spi(Wire) import UnladenCore

/// One way to serve a request: a resolved model and the key to call it with.
struct Candidate: Sendable, Hashable {
    /// The model reference, `provider/model`.
    var reference: String
    var target: ResolvedModel
    /// `nil` for endpoints without authentication, and for accounts that
    /// sign in (`signIn`), whose token is fetched at the attempt.
    var apiKey: String?
    /// The key's stable name (``UpstreamKey/name``); `""` without a key.
    var keyName: String
    /// How the provider's keys take turns.
    var poolStrategy: KeyPool.Strategy = .order
    /// How the account `keyName` signs in.
    var signIn: SignInKind?

    var upstreamProtocol: WireProtocol { target.endpoint.apiProtocol.wire }

    /// The upstream address this candidate calls.
    var endpointID: String { Self.endpointID(provider: target.provider, target.endpoint) }

    /// How an upstream address is named in ``HealthScope/endpoint(_:)``:
    /// the provider first, then a space.
    static func endpointID(provider: String, _ endpoint: Endpoint) -> String {
        "\(provider) \(endpoint.apiProtocol.rawValue) \(endpoint.baseURL)"
    }

    /// Its key, when it has one.
    var keyScope: HealthScope? {
        keyName.isEmpty ? nil : .key(provider: target.provider, keyName: keyName)
    }

    /// Its model through its key, when it has one.
    var keyModelScope: HealthScope? {
        keyName.isEmpty ? nil : .keyModel(provider: target.provider, keyName: keyName, model: target.model)
    }

    var endpointScope: HealthScope { .endpoint(endpointID) }
    var modelScope: HealthScope { .model(endpoint: endpointID, model: target.model) }

    /// Every scope whose cooldown keeps this candidate back.
    var scopes: [HealthScope] { [keyScope, keyModelScope].compactMap(\.self) + [endpointScope, modelScope] }
}

/// What a failure is recorded against: the narrowest thing it says is
/// wrong.
enum HealthScope: Hashable, Sendable {
    /// An upstream key: refused (401/402/403) or rate limited (429).
    case key(provider: String, keyName: String)
    /// An upstream address: unreachable, for every key and model.
    case endpoint(String)
    /// A model at an address: server errors, 404, broken replies.
    case model(endpoint: String, model: String)
    /// A model through one key: a rate limit the upstream counts per model
    /// (a day's tokens of one model, say). The key's other models, and the
    /// model through other keys, stay usable.
    case keyModel(provider: String, keyName: String, model: String)

    /// Whether this is about the key `keyName` of `provider`: the key, or
    /// one of its models.
    func concerns(provider: String, keyName: String) -> Bool {
        switch self {
        case .key(let p, let k), .keyModel(let p, let k, _): p == provider && k == keyName
        case .endpoint, .model: false
        }
    }
}


/// What a strategy may look at besides the candidates.
struct RoutingContext: Sendable {
    var clientProtocol: WireProtocol
    var stream: Bool
}

/// Orders a request's candidates. Implementations may keep state (the
/// rotation counter); new policies (weights, affinity) are new
/// conformances, the fallback loop does not change.
protocol RoutingStrategy: Sendable {
    /// - Parameter candidates: in route order, keys in key-pool order.
    func order(_ candidates: [Candidate], context: RoutingContext, health: HealthSnapshot) -> [Candidate]
}

/// Route order; within a model, keys in pool order, or from a
/// round-robin offset per provider for `rotate` pools; candidates cooling
/// down go last (still tried, in the same order, when nothing else is
/// left); disabled keys are left out.
final class KeyPoolOrdering: RoutingStrategy {
    private let counters = NIOLockedValueBox<[String: Int]>([:])

    init() {}

    func order(_ candidates: [Candidate], context: RoutingContext, health: HealthSnapshot) -> [Candidate] {
        // Group consecutive candidates of one model; rotate rotating pools.
        var groups: [[Candidate]] = []
        for candidate in candidates {
            if let last = groups.last?.last, last.reference == candidate.reference {
                groups[groups.count - 1].append(candidate)
            } else {
                groups.append([candidate])
            }
        }
        var ordered: [Candidate] = []
        for group in groups where !group.isEmpty {
            guard group[0].poolStrategy == .rotate, group.count > 1 else {
                ordered += group
                continue
            }
            let provider = group[0].target.provider
            let offset = counters.withLockedValue { counters -> Int in
                let value = counters[provider, default: 0]
                counters[provider] = value &+ 1
                return value
            }
            let start = offset % group.count
            ordered += group[start...] + group[..<start]
        }
        let usable = ordered.filter { !health.isDisabled($0) }
        let ready = usable.filter { !health.isCooling($0) }
        let cooling = usable.filter { health.isCooling($0) }
        return ready + cooling
    }
}

/// Health at one instant.
struct HealthSnapshot: Sendable {
    var now: ContinuousClock.Instant
    var cooldowns: [HealthScope: ContinuousClock.Instant]
    var disabled: Set<HealthScope> = []
    /// What started each cooldown (`429`, `unreachable`…).
    var reasons: [HealthScope: String] = [:]

    func isCooling(_ scope: HealthScope) -> Bool {
        guard let until = cooldowns[scope] else { return false }
        return until > now
    }

    func isCooling(_ candidate: Candidate) -> Bool {
        candidate.scopes.contains { isCooling($0) }
    }

    /// The longest cooldown keeping `candidate` back: until when, and why.
    func cooldown(of candidate: Candidate) -> (until: ContinuousClock.Instant, reason: String)? {
        candidate.scopes.compactMap { scope -> (ContinuousClock.Instant, String)? in
            guard let until = cooldowns[scope], until > now else { return nil }
            return (until, reasons[scope] ?? "")
        }.max { $0.0 < $1.0 }
    }

    /// A key refused again and again: not tried until the configuration
    /// is reloaded.
    func isDisabled(_ candidate: Candidate) -> Bool {
        candidate.keyScope.map { disabled.contains($0) } ?? false
    }
}

/// In-memory health: cooldowns that grow while failures repeat, and keys
/// disabled after repeated 401s.
final class HealthStore: Sendable {
    struct Entry: Sendable {
        var until: ContinuousClock.Instant
        /// Failures since the last success, for the doubling.
        var failures: Int
        /// What the last failure was.
        var reason = ""
    }

    struct State: Sendable {
        var entries: [HealthScope: Entry] = [:]
        var unauthorized: [HealthScope: Int] = [:]
        var disabled: Set<HealthScope> = []
    }

    private let state = NIOLockedValueBox(State())

    /// First cooldown after a 5xx, a broken reply or a connection failure.
    static let failureCooldown: Duration = .seconds(10)
    /// First cooldown after a 429 without a usable `Retry-After`.
    static let rateLimitCooldown: Duration = .seconds(30)
    /// Longest cooldown a doubling reaches, and the cap on `Retry-After`.
    static let maxCooldown: Duration = .seconds(300)
    /// After a 402 (out of credit): the key will not recover soon.
    static let paymentCooldown: Duration = .seconds(1800)
    /// After a 403 saying the account is suspended for its terms of
    /// service: an appeal takes longer than any retry.
    static let suspendedCooldown: Duration = .seconds(7200)
    /// After Google disables an account for its terms of service: it stays
    /// so, and asking again and again does the account no good. Editing the
    /// account or a restart has it asked again.
    static let disabledCooldown: Duration = .seconds(30 * 86400)
    /// The longest rest a plan's own reset time gives a key.
    static let longestPlanRest: Duration = .seconds(31 * 86400)
    /// Consecutive 401s after which a key is disabled.
    static let unauthorizedLimit = 2

    init() {}

    func snapshot() -> HealthSnapshot {
        let now = ContinuousClock.now
        return state.withLockedValue { state in
            let cooling = state.entries.filter { $0.value.until > now }
            return HealthSnapshot(
                now: now, cooldowns: cooling.mapValues(\.until), disabled: state.disabled,
                reasons: cooling.mapValues(\.reason),
            )
        }
    }

    /// Cools `scope`: `base` for a first failure, doubled for each one
    /// after it (up to ``maxCooldown``, or `base` when longer); a
    /// `retryAfter` the upstream sent replaces the doubling, up to
    /// `longest` when given. `reason` says what failed, for the panel.
    func recordFailure(_ scope: HealthScope, base: Duration, retryAfter: Duration? = nil, longest: Duration? = nil, reason: String = "") {
        let now = ContinuousClock.now
        state.withLockedValue { state in
            var entry = state.entries[scope] ?? Entry(until: now, failures: 0)
            // A failure long after the last one starts the doubling afresh.
            if entry.until + Self.maxCooldown < now { entry.failures = 0 }
            entry.failures += 1
            let cap = longest ?? max(base, Self.maxCooldown)
            let cooldown: Duration
            if let retryAfter {
                cooldown = min(retryAfter, cap)
            } else {
                cooldown = min(base * (1 << min(entry.failures - 1, 16)), cap)
            }
            entry.until = max(entry.until, now + cooldown)
            entry.reason = reason
            state.entries[scope] = entry
        }
    }

    /// Notes a 401 for `key`; true when this one disables it.
    func recordUnauthorized(_ key: HealthScope) -> Bool {
        state.withLockedValue { state in
            let count = state.unauthorized[key, default: 0] + 1
            state.unauthorized[key] = count
            return count >= Self.unauthorizedLimit && state.disabled.insert(key).inserted
        }
    }

    /// Clears what `candidate` answering disproves.
    func recordSuccess(_ candidate: Candidate) {
        state.withLockedValue { state in
            for scope in candidate.scopes { state.entries.removeValue(forKey: scope) }
            if let key = candidate.keyScope { state.unauthorized.removeValue(forKey: key) }
        }
    }

    /// Drops everything recorded against the scopes `matching` selects.
    func forget(_ matching: (HealthScope) -> Bool) {
        state.withLockedValue { state in
            state.entries = state.entries.filter { !matching($0.key) }
            state.unauthorized = state.unauthorized.filter { !matching($0.key) }
            state.disabled = state.disabled.filter { !matching($0) }
        }
    }

    /// Gives every disabled key another chance (a reload).
    func enableDisabledKeys() {
        state.withLockedValue { state in
            for key in state.disabled { state.unauthorized.removeValue(forKey: key) }
            state.disabled = []
        }
    }

    /// When a spent plan says it is back, in an error body: `resets_at`
    /// (Unix seconds) or `resets_in_seconds`, in the body or its `error`
    /// (ChatGPT's `usage_limit_reached`), or Zhipu's sentence 「您的限额将在
    /// 2026-12-13 20:00:00 重置」, on Beijing's clock.
    static func planReset(_ body: [UInt8], now: Date = Date()) -> Duration? {
        if case .object(let object)? = try? JSONValue(parsing: body) {
            for holder in [object["error"]?.objectValue, object].compactMap({ $0 }) {
                if let seconds = holder["resets_in_seconds"]?.numberValue?.int, seconds > 0 { return .seconds(seconds) }
                if let at = holder["resets_at"]?.numberValue?.int, let wait = until(Date(timeIntervalSince1970: Double(at)), now: now) {
                    return wait
                }
            }
        }
        let text = String(decoding: body, as: UTF8.self)
        guard let start = text.firstRange(of: "将在"), text[start.upperBound...].firstRange(of: "重置") != nil else { return nil }
        let stamp = text[start.upperBound...].drop { $0 == " " }.prefix(19)
        guard stamp.count == 19, let milliseconds = QuotaReader.milliseconds(rfc3339: stamp.replacing(" ", with: "T") + "+08:00") else {
            return nil
        }
        return until(Date(timeIntervalSince1970: Double(milliseconds) / 1000), now: now)
    }

    /// A `Retry-After`: seconds, or an HTTP date (`nil` once it has passed).
    static func retryAfter(_ value: String?, now: Date = Date()) -> Duration? {
        guard let value = value?.trimmingBlanks(), !value.isEmpty else { return nil }
        if let seconds = Int(value) { return seconds >= 0 ? .seconds(seconds) : nil }
        guard let date = httpDate(value) else { return nil }
        return until(date, now: now)
    }

    /// How long an error reply asks to wait: its `Retry-After`, else its
    /// rate-limit reset headers (`x-ratelimit-reset-requests`/`-tokens`,
    /// `anthropic-ratelimit-*-reset`…). Of those, the limits whose
    /// remaining count is 0 decide (the longest of them); when none says
    /// so, the soonest reset.
    static func retryAfter(_ headers: HTTPFields, now: Date = Date()) -> Duration? {
        if let value = headers[.retryAfter] { return retryAfter(value, now: now) }
        var exhausted: [Duration] = []
        var other: [Duration] = []
        for field in headers {
            let name = field.name.canonicalName
            let remaining: String
            if name.hasPrefix("x-ratelimit-reset") {
                remaining = "x-ratelimit-remaining" + name.dropFirst("x-ratelimit-reset".count)
            } else if name.hasPrefix("anthropic-ratelimit-"), name.hasSuffix("-reset") {
                remaining = String(name.dropLast("reset".count)) + "remaining"
            } else {
                continue
            }
            guard let wait = reset(field.value, now: now) else { continue }
            let left = HTTPField.Name(remaining).flatMap { headers[$0] }?.trimmingBlanks()
            if left == "0" { exhausted.append(wait) } else { other.append(wait) }
        }
        return exhausted.max() ?? other.min()
    }

    /// A rate-limit reset: a duration (`1s`, `6m0s`, `250ms`), an RFC 3339
    /// time, Unix seconds or milliseconds, or seconds to wait.
    static func reset(_ value: String, now: Date) -> Duration? {
        let value = value.trimmingBlanks()
        if let number = Double(value), number >= 0 {
            if number > 1e11 { return until(Date(timeIntervalSince1970: number / 1000), now: now) }
            if number > 1e8 { return until(Date(timeIntervalSince1970: number), now: now) }
            return .milliseconds(Int64((number * 1000).rounded()))
        }
        if let milliseconds = QuotaReader.milliseconds(rfc3339: value) {
            return until(Date(timeIntervalSince1970: Double(milliseconds) / 1000), now: now)
        }
        return goDuration(value)
    }

    /// The time from `now` to `date`; `nil` once it has passed.
    static func until(_ date: Date, now: Date) -> Duration? {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        return .milliseconds(Int64((seconds * 1000).rounded(.up)))
    }

    /// A duration as Go writes one: numbers each with a unit (`h`, `m`,
    /// `s`, `ms`, `us`/`µs`, `ns`), as in `1h2m3.5s`.
    static func goDuration(_ text: String) -> Duration? {
        let units: [(String, Double)] = [("ms", 1e-3), ("us", 1e-6), ("µs", 1e-6), ("ns", 1e-9), ("h", 3600), ("m", 60), ("s", 1)]
        var rest = Substring(text)
        var seconds = 0.0
        guard !rest.isEmpty else { return nil }
        while !rest.isEmpty {
            let number = rest.prefix { $0.isNumber || $0 == "." }
            guard let value = Double(number) else { return nil }
            rest = rest.dropFirst(number.count)
            guard let (unit, scale) = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            rest = rest.dropFirst(unit.count)
            seconds += value * scale
        }
        return .milliseconds(Int64((seconds * 1000).rounded(.up)))
    }

    /// An HTTP date in its preferred form, IMF-fixdate
    /// (`Sun, 06 Nov 1994 08:49:37 GMT`).
    static func httpDate(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 6, parts[0].hasSuffix(","), parts[5] == "GMT",
              let day = Int(parts[1]), (1...31).contains(day),
              let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].firstIndex(of: String(parts[2])),
              let year = Int(parts[3]), year >= 1970
        else { return nil }
        let time = parts[4].split(separator: ":").compactMap { Int($0) }
        guard time.count == 3, (0..<24).contains(time[0]), (0..<60).contains(time[1]), (0...60).contains(time[2]) else { return nil }
        // Days since 1970-01-01 of a proleptic Gregorian date.
        let y = month < 2 ? year - 1 : year
        let era = y / 400
        let yearOfEra = y - era * 400
        let shifted = (month + 10) % 12
        let dayOfYear = (153 * shifted + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let days = era * 146_097 + dayOfEra - 719_468
        return Date(timeIntervalSince1970: Double(days * 86400 + time[0] * 3600 + time[1] * 60 + time[2]))
    }
}


/// Why a request has no candidate.
struct PlanningError: Error, Sendable {
    var status: Int
    /// What the client is told.
    var message: String
    /// What the log is told, when it may say more than the client.
    var detail: String?
}

/// Builds a request's candidate list in route order.
///
/// Name resolution: the client's model
/// name (without Gemini's `models/`) is looked up as a route name, exact
/// then patterns; else, as a `provider/model` reference of a known
/// provider, it is passed through; else the `*` route serves it. Each
/// model is resolved preferring the client's protocol, so a provider that
/// speaks it is called without translation.
struct CandidatePlanner: Sendable {
    var configuration: GatewayConfiguration

    /// What a client model name is served by.
    struct Plan: Sendable, Equatable {
        /// The model references to try, in order, without repeats.
        var references: [String]
        /// The route's name; `nil` for a reference passed through.
        var route: String?
        /// The route's ``Route/fallbackMaxContext``; `nil` for a reference
        /// passed through.
        var fallbackMaxContext: Int?
    }

    /// The model references to try for `clientModel`, in order.
    func references(for clientModel: String, access: ClientAccess = .open) throws(PlanningError) -> [String] {
        try plan(for: clientModel, access: access).references
    }

    func plan(for clientModel: String, access: ClientAccess = .open) throws(PlanningError) -> Plan {
        let name = clientModel.hasPrefix("models/") ? String(clientModel.dropFirst(7)) : clientModel
        let routes = configuration.routes
        func serve(_ route: Route) -> Plan {
            var references: [String] = []
            for target in route.targets {
                let reference = target.reference(for: name)
                if !references.contains(reference) { references.append(reference) }
            }
            return Plan(references: references, route: route.name, fallbackMaxContext: route.fallbackMaxContext)
        }
        if let route = routes.named(name) {
            guard access.mayUse(name) else { throw Self.notAllowed(clientModel) }
            return serve(route)
        }
        if let (provider, _) = try? ProviderRegistry.parse(name), configuration.registry[provider] != nil {
            guard access.mayPassThrough(name) else { throw Self.notAllowed(clientModel) }
            do {
                _ = try configuration.registry.resolve(name)
            } catch {
                if case .invalidModelID(_, let reason) = error { throw Self.invalidModel(name, reason) }
            }
            return Plan(references: [name])
        }
        if let route = routes.catchAll {
            guard access.mayUse(name) else { throw Self.notAllowed(clientModel) }
            return serve(route)
        }
        throw PlanningError(status: 404, message: "model `\(clientModel)` is not served by this gateway")
    }

    func candidates(for clientModel: String, clientProtocol: WireProtocol, access: ClientAccess = .open) throws(PlanningError) -> [Candidate] {
        try candidates(for: plan(for: clientModel, access: access), clientModel: clientModel, clientProtocol: clientProtocol)
    }

    /// `plan`'s references, each with the keys of its provider's pool.
    func candidates(for plan: Plan, clientModel: String, clientProtocol: WireProtocol) throws(PlanningError) -> [Candidate] {
        let references = plan.references
        var candidates: [Candidate] = []
        var missingKeys: [String] = []
        var unresolved: [String] = []
        for reference in references {
            let target: ResolvedModel
            do {
                target = try configuration.registry.resolve(reference, preferring: APIProtocol(clientProtocol))
            } catch {
                if case .invalidModelID(_, let reason) = error { throw Self.invalidModel(reference, reason) }
                unresolved.append("\(reference): \(error)")
                continue
            }
            if configuration.goesWithoutKey(target.provider, at: target.endpoint) {
                candidates.append(Candidate(reference: reference, target: target, apiKey: nil, keyName: ""))
                continue
            }
            let pool = configuration.keyPools[target.provider]
            let keys = pool?.keys ?? []
            if keys.isEmpty { missingKeys.append(target.provider) }
            for key in keys {
                candidates.append(Candidate(
                    reference: reference, target: target, apiKey: key.apiKey, keyName: key.name,
                    poolStrategy: pool?.strategy ?? .order, signIn: key.signIn,
                ))
            }
        }
        guard !candidates.isEmpty else {
            let variables = missingKeys.map { UpstreamKeys.variables(for: $0, in: configuration.registry).joined(separator: " or ") }
            throw PlanningError(
                status: 503,
                message: "no upstream is available for model `\(clientModel)`",
                detail: !variables.isEmpty
                    ? "no API key configured for \(missingKeys.joined(separator: ", ")) (configure keys, or set \(variables.joined(separator: "; ")))"
                    : "cannot resolve \(unresolved.joined(separator: "; "))",
            )
        }
        return candidates
    }

    static func invalidModel(_ reference: String, _ reason: String) -> PlanningError {
        PlanningError(status: 400, message: "invalid model `\(reference)`: \(reason)")
    }

    static func notAllowed(_ model: String) -> PlanningError {
        PlanningError(status: 403, message: "model `\(model)` is not available with this key")
    }
}
