// The fallback loop: each candidate in turn, up to its first content.

import HTTPTypes
import Hummingbird
import NIOConcurrencyHelpers
import NIOCore
@_spi(Wire) import UnladenCore

extension Gateway {
    // MARK: Fallback loop

    enum AttemptOutcome: Sendable {
        case reply(Served)
        case failure(AttemptFailure)
    }

    /// The candidate that answered, and the warnings of its exchange.
    struct Served: Sendable {
        var candidate: Candidate
        var body: ServedBody
        /// Decoding the client's request plus transforming and encoding it
        /// for this candidate, merged (``WireWarning/merged(decoded:encoded:)``).
        var requestWarnings: [WireWarning]
        /// Decoding the upstream's reply (complete replies; a stream's are
        /// reported at its end).
        var responseWarnings: [WireWarning]
    }

    enum ServedBody: Sendable {
        case response(WireResponse)
        /// Read up to its first content; the rest is still to come.
        case events(PrimedEvents)
    }

    enum AttemptFailure: Sendable {
        /// A non-2xx upstream reply that ends the request (or the last one).
        case upstream(Candidate, UpstreamHTTPError)
        /// A failure without an upstream reply to forward.
        case gateway(status: Int, message: String, candidate: Candidate?)
        /// `--strict`: every candidate would have lost part of the request;
        /// the first candidate's lossy warnings.
        case strict([WireWarning])

        var candidate: Candidate? {
            switch self {
            case .upstream(let candidate, _): candidate
            case .gateway(_, _, let candidate): candidate
            case .strict: nil
            }
        }
    }

    /// The pauses before the last candidate is tried again, one per try.
    static let retryPauses: [Duration] = [.seconds(1), .seconds(2)]
    /// The longest wait an upstream may ask for before the last candidate
    /// is tried again.
    static let longestRetryWait: Duration = .seconds(10)
    /// What ``prime(_:)`` says of a stream that ends before any content.
    static let endedWithoutContent = "the stream ended without content"
    /// How a decoder's error for a stream cut short before its end begins.
    static let endedEarlyPrefix = "upstream stream ended early"

    /// Tries `candidates` in order until one answers: a complete reply, or
    /// a stream that reached its first content. Anything that goes wrong
    /// before that (an error status, an error event, a stream that ends
    /// empty or breaks off, `headTimeout`) moves on to the next candidate,
    /// since nothing has reached the client yet. Each candidate gets its
    /// own copy of `request` (value semantics), transformed and encoded for
    /// its endpoint.
    ///
    /// An error event before any content counts as the status its code
    /// stands for (``UpstreamFault``): a rate limit or a spent balance
    /// rests the key, and one that is the request's fault ends the request
    /// as a 400 would.
    ///
    /// A 400 or 422 that names something of the request the upstream will
    /// not take (a temperature, an effort level, an output limit over its
    /// own, thinking switched off, reasoning another upstream signed) is
    /// asked again once without it (``Refit``), and what it says of the
    /// model is remembered for later requests.
    ///
    /// With `strict`, a candidate whose request would lose something
    /// (``WireWarning/isEscalatedWhenStrict``, judged on the decoding
    /// warnings and its own transform and encoding warnings) is skipped
    /// without being called.
    ///
    /// Failures are recorded against their scope (``HealthScope``). An
    /// unreachable address is not tried again with the request's other
    /// keys.
    ///
    /// The last candidate left is tried again, up to ``retryPauses``'s
    /// count of times, when it fails in a way that may pass: a 5xx, a
    /// connection failure, a stream that ends without content or says the
    /// upstream is overloaded, a refusal of too many requests at once, or a
    /// 429 whose wait is short. It goes after the pause ``retryPauses`` gives,
    /// or the wait the upstream asks for, up to ``longestRetryWait`` (a
    /// longer one ends the request).
    func attempt(
        _ request: WireRequest,
        decodeWarnings: [WireWarning] = [],
        candidates: [Candidate],
        stream: Bool,
        clientHeaders: HTTPFields,
        session: String? = nil,
        strict: Bool = false,
        headTimeout: Duration? = nil,
        log: RequestLog = .silent,
        tracker: RequestTracker,
    ) async throws -> AttemptOutcome {
        var run = FallbackRun(
            gateway: self, request: request, decodeWarnings: decodeWarnings, stream: stream, clientHeaders: clientHeaders,
            session: session, strict: strict, headTimeout: headTimeout, log: log, tracker: tracker, remaining: candidates[...],
        )
        return try await run.outcome()
    }

    /// The transport to an account's upstream: Code Assist's envelope for
    /// an Antigravity account, the plain one otherwise.
    func upstreamTransport(signIn: SignInKind?, provider: String, account: String) -> any HTTPTransport {
        guard signIn == .antigravity else { return transport }
        // Without a project Code Assist answers with an error, which is reported.
        let project = signIns.credentials(provider: provider, account: account)?.project ?? ""
        return CodeAssistTransport(base: transport, project: project)
    }

    // MARK: First content

    enum PrimeOutcome: Sendable {
        case ready(PrimedEvents)
        /// What went wrong, and the error event when the upstream sent one.
        case failed(String, WireStreamError? = nil)
    }

    /// Reads `events` up to the first event worth sending (content, or the
    /// finish of an empty reply): an error event, a stream that ends or
    /// breaks off before it, is a failure. So is a finish without a reason
    /// before any content (a Chat stream of a role chunk and `[DONE]`): an
    /// empty reply the upstream meant says why it stopped.
    static func prime(_ events: UpstreamEventStream) async throws -> PrimeOutcome {
        var iterator = events.makeAsyncIterator()
        var buffered: [WireEvent] = []
        do {
            while let event = try await iterator.next() {
                if case .error(let error) = event { return .failed(UpstreamFault.message(of: error), error) }
                if case .finish(let finish) = event, finish.reason == nil { return .failed(Self.endedWithoutContent) }
                buffered.append(event)
                if event.startsTheReply { return .ready(PrimedEvents(buffered: buffered, iterator: iterator)) }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            return .failed("the stream broke off: \(error)")
        }
        return .failed(Self.endedWithoutContent)
    }
}
