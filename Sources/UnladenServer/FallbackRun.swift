// One request's way through its candidates.

import HTTPTypes
@_spi(Wire) import UnladenCore

/// The state of ``Gateway/attempt(_:decodeWarnings:candidates:stream:clientHeaders:session:strict:headTimeout:log:tracker:)``.
struct FallbackRun {
    let gateway: Gateway
    let request: WireRequest
    let decodeWarnings: [WireWarning]
    let stream: Bool
    let clientHeaders: HTTPFields
    let session: String?
    let strict: Bool
    let headTimeout: Duration?
    let log: RequestLog
    let tracker: RequestTracker

    /// The candidates still to try, in order.
    var remaining: ArraySlice<Candidate>
    /// The last failure, which the client is told when none is left.
    private var last: Gateway.AttemptFailure?
    private var strictWarnings: [WireWarning]?
    private var unreachable: Set<String> = []
    /// Sign-in tokens the vendor turned away: the account is tried once
    /// more with a refreshed one.
    private var rejected: [String: String] = [:]
    /// What each candidate's refusals asked this request to go without.
    private var refitted: [Candidate: [Refit]] = [:]
    private var retries = 0
    /// The pause before the next candidate.
    private var pending: Duration?

    init(
        gateway: Gateway, request: WireRequest, decodeWarnings: [WireWarning], stream: Bool, clientHeaders: HTTPFields,
        session: String?, strict: Bool, headTimeout: Duration?, log: RequestLog, tracker: RequestTracker, remaining: ArraySlice<Candidate>,
    ) {
        self.gateway = gateway
        self.request = request
        self.decodeWarnings = decodeWarnings
        self.stream = stream
        self.clientHeaders = clientHeaders
        self.session = session
        self.strict = strict
        self.headTimeout = headTimeout
        self.log = log
        self.tracker = tracker
        self.remaining = remaining
    }

    /// Where trying a candidate leads, and what is noted of it.
    private enum Step {
        case next(String)
        case end(Gateway.AttemptOutcome, String)
    }

    mutating func outcome() async throws -> Gateway.AttemptOutcome {
        while let candidate = remaining.popFirst() {
            if let wait = pending {
                pending = nil
                try await gateway.pause(wait)
            }
            try Task.checkCancellation()
            let began = ContinuousClock.now
            let step: Step
            do {
                step = try await attempt(candidate)
            } catch {
                tracker.tried(candidate, outcome: "cancelled", since: began)
                throw error
            }
            switch step {
            case .next(let note):
                tracker.tried(candidate, outcome: note, since: began)
            case .end(let outcome, let note):
                tracker.tried(candidate, outcome: note, since: began)
                return outcome
            }
        }
        if let last { return .failure(last) }
        if let strictWarnings { return .failure(.strict(strictWarnings)) }
        return .failure(.gateway(status: 503, message: "no upstream available", candidate: nil))
    }

    // MARK: One candidate

    /// Throws only when the request is cancelled.
    private mutating func attempt(_ candidate: Candidate) async throws -> Step {
        if unreachable.contains(candidate.endpointID) { return .next("skipped: endpoint unreachable") }
        var apiKey = candidate.apiKey
        if candidate.signIn != nil {
            do {
                apiKey = try await gateway.signIns.token(
                    provider: candidate.target.provider, account: candidate.keyName, transport: gateway.transport,
                    rejected: rejected[account(of: candidate)],
                )
            } catch {
                return try noToken(for: candidate, error)
            }
        }
        let call = UpstreamCall(
            target: candidate.target, apiKey: apiKey,
            transport: gateway.upstreamTransport(signIn: candidate.signIn, provider: candidate.target.provider, account: candidate.keyName),
            session: session,
        )
        let prepared: UpstreamRequest
        do {
            var request = request
            for refit in gateway.learned.refits(for: candidate) + (refitted[candidate] ?? []) { refit.apply(to: &request) }
            prepared = try call.prepare(request, stream: stream, clientHeaders: clientHeaders)
        } catch {
            last = .gateway(status: 500, message: "cannot call \(candidate.reference): \(error)", candidate: candidate)
            return .next("cannot call: \(error)")
        }
        let warnings = WireWarning.merged(decoded: decodeWarnings, encoded: prepared.warnings)
        if strict {
            let lossy = warnings.filter(\.isEscalatedWhenStrict)
            if !lossy.isEmpty {
                strictWarnings = strictWarnings ?? lossy
                return .next("skipped: would lose part of the request (strict)")
            }
        }
        do {
            let (reply, primed) = try await send(prepared, through: call)
            let body: Gateway.ServedBody
            switch (reply.body, primed) {
            case (.response(let response), _): body = .response(response)
            case (.events, .ready(let events)?): body = .events(events)
            case (.events, .failed(let message, let error)?): return failedBeforeContent(candidate, message: message, error: error)
            case (.events, nil): return .next("skipped") // not reached: an event stream is always primed
            }
            gateway.health.recordSuccess(candidate)
            return .end(.reply(Gateway.Served(
                candidate: candidate, body: body, requestWarnings: warnings,
                responseWarnings: Array(reply.warnings.dropFirst(prepared.warnings.count)),
            )), "ok")
        } catch let error as UpstreamError {
            return failed(candidate, with: error, sent: prepared, apiKey: apiKey)
        } catch {
            return try notAnswered(by: candidate, error)
        }
    }

    /// Sends the request and reads the reply, a stream up to its first
    /// content, within the time a target is given.
    private func send(_ prepared: UpstreamRequest, through call: UpstreamCall) async throws -> (UpstreamReply, Gateway.PrimeOutcome?) {
        let stream = stream
        return try await within(headTimeout) { () async throws -> (UpstreamReply, Gateway.PrimeOutcome?) in
            let reply = try await call.send(prepared, stream: stream)
            guard case .events(let events) = reply.body else { return (reply, nil) }
            return (reply, try await Gateway.prime(events))
        }
    }

    // MARK: Failures

    private mutating func noToken(for candidate: Candidate, _ error: SignInError) throws -> Step {
        if Task.isCancelled { throw CancellationError() }
        // Not signed in stays so until someone signs in; a failed refresh
        // may pass.
        if !error.needsSignIn, let scope = candidate.keyScope {
            gateway.health.recordFailure(scope, base: HealthStore.failureCooldown, reason: "token refresh failed")
        }
        last = .gateway(status: error.needsSignIn ? 401 : 502, message: error.message, candidate: candidate)
        return .next(error.needsSignIn ? "not signed in" : "token refresh failed")
    }

    private mutating func failedBeforeContent(_ candidate: Candidate, message: String, error: WireStreamError?) -> Step {
        var fault = error.map(UpstreamFault.init) ?? UpstreamFault(brokenStream: message)
        // The decoder tells of a stream cut short as an error of its own.
        if message == Gateway.endedWithoutContent || message.hasPrefix(Gateway.endedEarlyPrefix) { fault.mayPass = true }
        return act(on: fault, of: candidate, as: .gateway(
            status: fault.status, message: "\(candidate.reference) failed before any content: \(message)", candidate: candidate,
        ), noted: "failed before any content: \(message)")
    }

    private mutating func failed(_ candidate: Candidate, with error: UpstreamError, sent prepared: UpstreamRequest, apiKey: String?) -> Step {
        switch error {
        case .http(let http):
            return refused(by: candidate, http, sent: prepared, apiKey: apiKey)
        case .decoding(let decoding, _):
            gateway.health.recordFailure(candidate.modelScope, base: HealthStore.failureCooldown, reason: "reply cannot be decoded")
            last = .gateway(status: 502, message: "\(candidate.reference) sent a reply that cannot be decoded: \(decoding)", candidate: candidate)
            return .next("reply cannot be decoded")
        case .stream(let error):
            let fault = UpstreamFault(error)
            let message = UpstreamFault.message(of: error)
            return act(
                on: fault, of: candidate,
                as: .gateway(status: fault.status, message: "\(candidate.reference) failed: \(message)", candidate: candidate),
                noted: "error: \(message)",
            )
        case .invalidBaseURL(let url):
            last = .gateway(status: 500, message: "invalid base URL \(url)", candidate: candidate)
            return .next("invalid base URL")
        }
    }

    /// An error status: the same candidate goes again at once when a
    /// refreshed token, or a request without what it refused, may do.
    private mutating func refused(by candidate: Candidate, _ answered: UpstreamHTTPError, sent prepared: UpstreamRequest, apiKey: String?) -> Step {
        let fault = UpstreamFault(answered)
        var http = answered
        if fault.status != answered.status.code { http.status = HTTPResponse.Status(code: fault.status) }
        if fault.status == 401, candidate.signIn != nil, rejected[account(of: candidate)] == nil, let apiKey {
            rejected[account(of: candidate)] = apiKey
            remaining.insert(candidate, at: remaining.startIndex)
            last = .upstream(candidate, http)
            return .next("401: trying again with a refreshed token")
        }
        let refits = Refit.read(status: fault.status, body: http.body, sent: prepared.wire)
            .filter { refit in refitted[candidate]?.contains { $0.kind == refit.kind } != true }
        if !refits.isEmpty {
            refitted[candidate, default: []] += refits
            gateway.learned.learn(refits, for: candidate)
            remaining.insert(candidate, at: remaining.startIndex)
            last = .upstream(candidate, http)
            return .next("\(fault.status): asked again " + refits.map(\.note).joined(separator: ", "))
        }
        let sent = answered.status.code
        return act(
            on: fault, of: candidate, as: .upstream(candidate, http),
            noted: fault.status == sent ? "\(sent)" : "\(sent), read as \(fault.status)",
        )
    }

    /// No reply to read: too slow, too large, or no connection.
    private mutating func notAnswered(by candidate: Candidate, _ error: any Error) throws -> Step {
        switch error {
        case is TimedOut:
            // Slow but alive: no cooldown.
            let limit = headTimeout.map { " within \($0)" } ?? ""
            last = .gateway(status: 504, message: "\(candidate.reference) sent no content\(limit)", candidate: candidate)
            return .next("no content\(limit)")
        case let error as HTTPResponseBodyTooLargeError:
            gateway.health.recordFailure(candidate.modelScope, base: HealthStore.failureCooldown, reason: "reply too large")
            last = .gateway(
                status: 502, message: "\(candidate.reference) sent a reply larger than \(error.maxBytes) bytes", candidate: candidate,
            )
            return .next("reply too large")
        default:
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            gateway.health.recordFailure(candidate.endpointScope, base: HealthStore.failureCooldown, reason: "unreachable")
            unreachable.insert(candidate.endpointID)
            last = .gateway(status: 502, message: "\(candidate.reference) is unreachable: \(error)", candidate: candidate)
            tryAgain(candidate)
            return .next("unreachable")
        }
    }

    /// Ends the request when `fault` is its own; else rests what the fault
    /// is about and goes on.
    private mutating func act(on fault: UpstreamFault, of candidate: Candidate, as failure: Gateway.AttemptFailure, noted note: String) -> Step {
        guard fault.movesOn else { return .end(.failure(failure), note) }
        if fault.rest(candidate, in: gateway.health) {
            log.emit(
                "key \(candidate.keyName) of \(candidate.target.provider) is disabled after \(HealthStore.unauthorizedLimit) "
                    + "refusals in a row (401); reload the configuration to use it again",
            )
        }
        last = failure
        if fault.mayPass { tryAgain(candidate, wait: fault.wait) }
        return .next(note)
    }

    /// Puts `candidate` back to be tried again after a pause, when nothing
    /// else would be tried.
    private mutating func tryAgain(_ candidate: Candidate, wait: Duration? = nil) {
        guard retries < Gateway.retryPauses.count, remaining.allSatisfy({ unreachable.contains($0.endpointID) }) else { return }
        let wait = wait ?? Gateway.retryPauses[retries]
        guard wait <= Gateway.longestRetryWait else { return }
        retries += 1
        pending = wait
        unreachable.remove(candidate.endpointID)
        remaining.insert(candidate, at: remaining.startIndex)
    }

    private func account(of candidate: Candidate) -> String {
        SignIns.key(candidate.target.provider, candidate.keyName)
    }
}
